// test/secure_pairing_laptop_identity_test.dart
//
// Regression tests for finishSecurePairing()'s laptop-device-id
// persistence side effect: after a successful laptop pairing the phone
// remembers exactly the device_id the laptop returned, scoped to the
// signed-in account; nothing is saved when pairing fails or the
// returned device_id is empty/malformed.
//
// The real finishSecurePairing() runs against a scripted, certificate-
// free transport injected through setPairingClientForTesting, with the
// private pairing session state populated through
// setPairingStateForTesting. No socket, no laptop, no network.

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/paired_laptop_device_id.dart';

import 'support/fake_secure_storage.dart';

/// Valid 64-hex-char fingerprint accepted by LaptopTrust.savePin().
final _validFingerprint = 'a' * 64;

class _PairingScriptedClient extends http.BaseClient {
  final Map<String, http.Response> _responses = <String, http.Response>{};
  final List<http.Request> requests = <http.Request>[];

  void json(String method, String path, Object body, [int status = 200]) {
    // Normalize cert_sha256 to a valid 64-hex-char fingerprint so
    // LaptopTrust.savePin() accepts it.
    if (body is Map && body.containsKey('cert_sha256')) {
      body = Map<String, dynamic>.from(body)
        ..['cert_sha256'] = _validFingerprint;
    }
    _responses['$method $path'] = http.Response(
      jsonEncode(body),
      status,
      headers: <String, String>{'content-type': 'application/json'},
    );
  }

  void text(String method, String path, String body, [int status = 200]) {
    _responses['$method $path'] = http.Response(
      body,
      status,
      headers: <String, String>{'content-type': 'text/plain'},
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final req = request as http.Request;
    requests.add(req);
    final key = '${req.method} ${req.url.path}';
    final response = _responses[key] ??
        http.Response('{}', 404,
            headers: <String, String>{'content-type': 'application/json'});
    return http.StreamedResponse(
      Stream<List<int>>.fromIterable(<List<int>>[response.bodyBytes]),
      response.statusCode,
      headers: response.headers,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _PairingScriptedClient client;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    setUpSecureStorageMock();
    client = _PairingScriptedClient();

    ApiService.simulateColdStartForTesting();
    ApiService.setPairingClientForTesting(client);

    ApiService.setPairingStateForTesting(
      base: 'https://laptop.test',
      sessionId: 'session-1',
      fingerprint: _validFingerprint,
      expectedCode: '123456',
    );
    ApiService.setAuthStateForTesting(onlineToken: 'online-a');
    ApiService.setBaseUrlsForTesting(
      laptop: 'https://laptop.test',
      online: 'https://online.test',
    );
  });

  tearDown(() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.clear();

    ApiService.setPairingClientForTesting(null);
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
    ApiService.cancelSecurePairing();
  });

  Future<void> seedAccount(String accountId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('last_signed_in_online_user_id', accountId);
  }

  // ---------------------------------------------------------------
  // A. Saves exactly the returned device_id
  // ---------------------------------------------------------------

  test('18 finishSecurePairing() saves exactly the device_id returned by the '
       'successful laptop pairing response', () async {
    await seedAccount('account-a');

    client.json('POST', '/api/v1/system/pair', <String, dynamic>{
      'local_token': 'local-token-1',
      'cert_sha256': 'aa:bb:cc',
      'device_id': 'laptop-returned-id',
    });

    final success = await ApiService.finishSecurePairing('123456');

    expect(success, isTrue);
    expect(await PairedLaptopDeviceId.read('account-a'), 'laptop-returned-id');
  });

  test('18b saves for the correct account only', () async {
    await seedAccount('account-a');

    client.json('POST', '/api/v1/system/pair', <String, dynamic>{
      'local_token': 'local-token-1',
      'cert_sha256': 'aa:bb:cc',
      'device_id': 'laptop-a-id',
    });

    await ApiService.finishSecurePairing('123456');

    expect(await PairedLaptopDeviceId.read('account-a'), 'laptop-a-id');
    expect(await PairedLaptopDeviceId.read('account-b'), isNull);
  });

  // ---------------------------------------------------------------
  // B. Nothing saved when pairing fails
  // ---------------------------------------------------------------

  test('19 does not save a device ID when pairing fails', () async {
    await seedAccount('account-a');

    // Pairing rejected: non-200 status.
    client.json('POST', '/api/v1/system/pair', <String, dynamic>{
      'detail': 'code mismatch',
    }, 400);

    final success = await ApiService.finishSecurePairing('wrong');

    expect(success, isFalse);
    expect(await PairedLaptopDeviceId.read('account-a'), isNull);
  });

  test('19b does not save when the laptop is unreachable', () async {
    await seedAccount('account-a');

    // Simulate a network failure.
    final errorClient = _PairingScriptedClient()..requests;
    // Override with a client that throws.
    ApiService.setPairingClientForTesting(_ThrowingClient());

    final success = await ApiService.finishSecurePairing('123456');

    expect(success, isFalse);
    expect(await PairedLaptopDeviceId.read('account-a'), isNull);

    ApiService.setPairingClientForTesting(client);
  });

  // ---------------------------------------------------------------
  // C. Empty / malformed device ID
  // ---------------------------------------------------------------

  test('20 does not save an empty device ID', () async {
    await seedAccount('account-a');

    client.json('POST', '/api/v1/system/pair', <String, dynamic>{
      'local_token': 'local-token-1',
      'cert_sha256': 'aa:bb:cc',
      'device_id': '',
    });

    final success = await ApiService.finishSecurePairing('123456');

    expect(success, isTrue);
    expect(await PairedLaptopDeviceId.read('account-a'), isNull);
  });

  test('20b does not save a missing device ID', () async {
    await seedAccount('account-a');

    client.json('POST', '/api/v1/system/pair', <String, dynamic>{
      'local_token': 'local-token-1',
      'cert_sha256': 'aa:bb:cc',
    });

    final success = await ApiService.finishSecurePairing('123456');

    expect(success, isTrue);
    expect(await PairedLaptopDeviceId.read('account-a'), isNull);
  });

  test('20c does not save a non-string device ID', () async {
    await seedAccount('account-a');

    client.json('POST', '/api/v1/system/pair', <String, dynamic>{
      'local_token': 'local-token-1',
      'cert_sha256': 'aa:bb:cc',
      'device_id': 12345,
    });

    final success = await ApiService.finishSecurePairing('123456');

    expect(success, isTrue);
    expect(await PairedLaptopDeviceId.read('account-a'), isNull);
  });
}

/// A client whose every request throws, simulating total unreachability.
class _ThrowingClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    throw Exception('laptop unreachable');
  }
}
