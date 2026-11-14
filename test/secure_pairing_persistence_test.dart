// test/secure_pairing_persistence_test.dart
//
// Regression tests for finishSecurePairing() persistence of the laptop's
// device_id.
//
// finishSecurePairing() saves the device_id returned by the laptop's
// successful pairing response into PairedLaptopDeviceId, scoped to the
// current account. It must not save anything when pairing fails, and
// must not save an empty or malformed device_id.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/paired_laptop_device_id.dart';

import 'support/fake_secure_storage.dart';

const String _pairBase = 'http://laptop.test';
const String _pairPath = '/api/v1/system/pair';

String _validFingerprint = 'a' * 64; // 64 lowercase hex chars
const String _validLocalToken = 'local-session-token';
const String _validDeviceId = 'laptop-abc12345';
const String _accountId = 'account-1';

/// Scripted http.Client for the laptop pairing endpoint.
class _PairingClient extends http.BaseClient {
  final List<http.Request> requests = <http.Request>[];

  final List<Object> _queue = <Object>[];

  void enqueue(Object step) => _queue.add(step);

  void ok({
    String? localToken,
    String? deviceId,
    String? certSha256,
  }) {
    _queue.add(http.Response(
      jsonEncode(<String, dynamic>{
        'local_token': localToken ?? _validLocalToken,
        'device_id': deviceId ?? _validDeviceId,
        'cert_sha256': certSha256 ?? _validFingerprint,
      }),
      200,
      headers: const <String, String>{'content-type': 'application/json'},
    ));
  }

  void fail(int statusCode, [String body = '{}']) {
    _queue.add(http.Response(
      body,
      statusCode,
      headers: const <String, String>{'content-type': 'application/json'},
    ));
  }

  void networkError() => _queue.add(TimeoutException('offline'));

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request as http.Request);

    if (_queue.isEmpty) {
      return http.StreamedResponse(
        Stream<List<int>>.fromIterable(<List<int>>[]),
        404,
        request: request,
      );
    }

    final step = _queue.removeAt(0);

    if (step is Exception) throw step;
    if (step is Error) throw step;

    final response = step as http.Response;

    return http.StreamedResponse(
      Stream<List<int>>.fromIterable(<List<int>>[response.bodyBytes]),
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _PairingClient client;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    setUpSecureStorageMock();

    client = _PairingClient();

    ApiService.simulateColdStartForTesting();
    ApiService.setPairingClientForTesting(client);
    ApiService.setPairingStateForTesting(
      base: _pairBase,
      sessionId: 'session-1',
      fingerprint: _validFingerprint,
      expectedCode: '123456',
    );
    // Set the account id so currentAccountId() returns it.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'last_signed_in_online_user_id',
      _accountId,
    );

    // finishSecurePairing() requires an online token (hasOnlineToken);
    // the pairing persistence tests exercise the device_id save path,
    // not the auth gate, so set a dummy online token.
    ApiService.setAuthStateForTesting(onlineToken: 'test-online-token');
  });

  tearDown(() {
    ApiService.setPairingClientForTesting(null);
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
  });

  // ---------------------------------------------------------------
  // 18. finishSecurePairing() saves exactly the device_id returned by
  //     the successful laptop pairing response.
  // ---------------------------------------------------------------

  test('saves the device id returned by successful pairing', () async {
    client.ok(deviceId: _validDeviceId);

    expect(await ApiService.finishSecurePairing('123456'), isTrue);

    expect(
      await PairedLaptopDeviceId.read(_accountId),
      _validDeviceId,
    );

    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(PairedLaptopDeviceId.keyFor(_accountId)),
      _validDeviceId,
    );
  });

  // ---------------------------------------------------------------
  // 19. It does not save a device ID when pairing fails.
  // ---------------------------------------------------------------

  test('does not save a device id when pairing fails', () async {
    client.fail(400, jsonEncode(<String, dynamic>{'detail': 'bad code'}));

    expect(await ApiService.finishSecurePairing('000000'), isFalse);

    expect(await PairedLaptopDeviceId.read(_accountId), isNull);

    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(PairedLaptopDeviceId.keyFor(_accountId)),
      isNull,
    );
  });

  test('does not save a device id on network error', () async {
    client.networkError();

    expect(await ApiService.finishSecurePairing('123456'), isFalse);

    expect(await PairedLaptopDeviceId.read(_accountId), isNull);
  });

  // ---------------------------------------------------------------
  // 20. It does not save an empty or malformed device ID.
  // ---------------------------------------------------------------

  test('does not save an empty device id', () async {
    client.ok(deviceId: '');

    expect(await ApiService.finishSecurePairing('123456'), isTrue);

    expect(await PairedLaptopDeviceId.read(_accountId), isNull);
  });

  test('does not save a null device id', () async {
    // Response without device_id field at all.
    client.enqueue(http.Response(
      jsonEncode(<String, dynamic>{
        'local_token': _validLocalToken,
        'cert_sha256': _validFingerprint,
      }),
      200,
      headers: const <String, String>{'content-type': 'application/json'},
    ));

    expect(await ApiService.finishSecurePairing('123456'), isTrue);

    expect(await PairedLaptopDeviceId.read(_accountId), isNull);
  });

  test('does not save a non-string device id', () async {
    client.enqueue(http.Response(
      jsonEncode(<String, dynamic>{
        'local_token': _validLocalToken,
        'device_id': 12345,
        'cert_sha256': _validFingerprint,
      }),
      200,
      headers: const <String, String>{'content-type': 'application/json'},
    ));

    expect(await ApiService.finishSecurePairing('123456'), isTrue);

    expect(await PairedLaptopDeviceId.read(_accountId), isNull);
  });

  // Even when device_id is not saved, the local session is still
  // established (pairing itself succeeded).
  test('pairing still succeeds when device id is not saved', () async {
    client.enqueue(http.Response(
      jsonEncode(<String, dynamic>{
        'local_token': _validLocalToken,
        'cert_sha256': _validFingerprint,
      }),
      200,
      headers: const <String, String>{'content-type': 'application/json'},
    ));

    expect(await ApiService.finishSecurePairing('123456'), isTrue);
    expect(ApiService.localTokenForTesting, _validLocalToken);
  });
}
