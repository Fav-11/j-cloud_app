// test/relay_laptop_device_id_selection_test.dart
//
// Regression tests for RelayService._findLaptopDeviceId(): the path that
// selects which laptop a relay session targets. These rules protect the
// pairing: the selected laptop must be the one the user actually paired
// with (read from PairedLaptopDeviceId), it must be registered and
// active in the online device list, and the client must never fall back
// to a different registered laptop when the paired one is missing,
// revoked, or inactive.
//
// Tests exercise the production selection logic through the
// findLaptopDeviceIdForTesting seam against a scripted devices-list
// transport - no socket, no live backend, no paired laptop required.

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/relay_service.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/paired_laptop_device_id.dart';

Future<http.Response?> _devicesResponse(
  List<Map<String, dynamic>> devices, {
  int statusCode = 200,
  bool malformed = false,
}) async {
  if (malformed) {
    return http.Response('not-json-at-all', statusCode);
  }
  return http.Response(
    jsonEncode(<String, dynamic>{'devices': devices}),
    statusCode,
    headers: <String, String>{'content-type': 'application/json'},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.clear();

    RelayService.ensureRelayBaseUrlForTesting = null;
    RelayService.shutdownForTesting = null;
  });

  Future<void> seedAccount(String accountId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('last_signed_in_online_user_id', accountId);
  }

  Future<String?> findId(String token, {required Future<http.Response?> Function(String, String)? get}) async {
    return RelayService.findLaptopDeviceIdForTesting(token, get: get!);
  }

  // ---------------------------------------------------------------
  // A. Paired-ID selection
  // ---------------------------------------------------------------

  test('9 returns the saved ID when it exists and has active status',
      () async {
    await seedAccount('account-a');
    await PairedLaptopDeviceId.save('account-a', 'laptop-active');

    final result = await findId('online-a', get: (_, __) async =>
        _devicesResponse(<Map<String, dynamic>>[
          <String, dynamic>{'device_id': 'laptop-active', 'status': 'active'},
        ]));

    expect(result, 'laptop-active');
  });

  test('10 returns null if no paired ID is saved', () async {
    await seedAccount('account-a');

    final result = await findId('online-a', get: (_, __) async =>
        _devicesResponse(<Map<String, dynamic>>[
          <String, dynamic>{'device_id': 'laptop-other', 'status': 'active'},
        ]));

    expect(result, isNull);
  });

  test('11 returns null if the saved ID is missing from the device list',
      () async {
    await seedAccount('account-a');
    await PairedLaptopDeviceId.save('account-a', 'laptop-missing');

    final result = await findId('online-a', get: (_, __) async =>
        _devicesResponse(<Map<String, dynamic>>[
          <String, dynamic>{'device_id': 'laptop-other', 'status': 'active'},
        ]));

    expect(result, isNull);
  });

  test('12 returns null if the saved ID has revoked status', () async {
    await seedAccount('account-a');
    await PairedLaptopDeviceId.save('account-a', 'laptop-revoked');

    final result = await findId('online-a', get: (_, __) async =>
        _devicesResponse(<Map<String, dynamic>>[
          <String, dynamic>{'device_id': 'laptop-revoked', 'status': 'revoked'},
        ]));

    expect(result, isNull);
  });

  test('13 returns null if the saved ID has inactive or another non-active status',
      () async {
    await seedAccount('account-a');
    await PairedLaptopDeviceId.save('account-a', 'laptop-inactive');

    for (final status in <String>['inactive', 'offline', 'pending', 'unknown']) {
      final result = await findId('online-a', get: (_, __) async =>
          _devicesResponse(<Map<String, dynamic>>[
            <String, dynamic>{'device_id': 'laptop-inactive', 'status': status},
          ]));
      expect(result, isNull, reason: 'status=$status');
    }
  });

  test('14 never falls back to the first non-phone device', () async {
    await seedAccount('account-a');
    await PairedLaptopDeviceId.save('account-a', 'laptop-paired');

    // The list contains an active, different laptop but NOT the paired one.
    final result = await findId('online-a', get: (_, __) async =>
        _devicesResponse(<Map<String, dynamic>>[
          <String, dynamic>{'device_id': 'laptop-other', 'status': 'active'},
          <String, dynamic>{'device_id': 'laptop-third', 'status': 'active'},
        ]));

    expect(result, isNull);
  });

  test('15 does not accept a different laptop merely because it belongs to the same account',
      () async {
    await seedAccount('account-a');
    await PairedLaptopDeviceId.save('account-a', 'laptop-paired');

    // A different active laptop registered for the same account must not
    // be substituted for the paired one.
    final result = await findId('online-a', get: (_, __) async =>
        _devicesResponse(<Map<String, dynamic>>[
          <String, dynamic>{'device_id': 'laptop-substitute', 'status': 'active'},
        ]));

    expect(result, isNull);
  });

  // ---------------------------------------------------------------
  // B. Online API failures
  // ---------------------------------------------------------------

  test('16 handles online API errors without selecting another laptop', () async {
    await seedAccount('account-a');
    await PairedLaptopDeviceId.save('account-a', 'laptop-paired');

    for (final status in <int>[401, 403, 404, 500, 502, 503]) {
      final result = await findId('online-a', get: (_, __) async =>
          _devicesResponse(<Map<String, dynamic>>[], statusCode: status));
      expect(result, isNull, reason: 'status=$status');
    }
  });

  test('17 handles malformed device-list responses safely', () async {
    await seedAccount('account-a');
    await PairedLaptopDeviceId.save('account-a', 'laptop-paired');

    // Non-200 status with no parseable body.
    final result1 = await findId('online-a', get: (_, __) async =>
        _devicesResponse(<Map<String, dynamic>>[], statusCode: 500));
    expect(result1, isNull);

    // Body that is not JSON.
    final result2 = await findId('online-a', get: (_, __) async =>
        _devicesResponse(<Map<String, dynamic>>[], malformed: true));
    expect(result2, isNull);

    // JSON but not a device list map.
    final result3 = await findId('online-a', get: (_, __) async =>
        http.Response('"just a string"', 200,
            headers: <String, String>{'content-type': 'application/json'}));
    expect(result3, isNull);

    // JSON map without a devices list.
    final result4 = await findId('online-a', get: (_, __) async =>
        http.Response(jsonEncode(<String, dynamic>{'other': []}), 200,
            headers: <String, String>{'content-type': 'application/json'}));
    expect(result4, isNull);
  });
}
