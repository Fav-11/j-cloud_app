// test/phone_device_identity_test.dart
//
// The phone's device identity is ACCOUNT-BOUND: `POST /devices/register`
// creates a device row under the token's account and relay sessions
// validate it inside that account. This suite drives the production
// lifecycle:
//
//   * RelayService.ensurePhoneDeviceIdForTesting - the real
//     read -> generate -> register -> persist path used by relay setup.
//   * ApiService.checkRevocation        - the real revocation check.
//   * ApiService.loginResult            - the real sign-in/account bind.
//   * ApiService.clearSession           - the real normal sign-out.
//   * OnlineService.deleteAccount       - the real account deletion.
//
// Only transports are scripted (existing HttpPool seam plus the identity
// registration seam); no identity logic is duplicated here.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/online_service.dart';
import 'package:my_cloud_app/services/phone_device_identity.dart';
import 'package:my_cloud_app/services/relay_service.dart';

import 'support/fake_secure_storage.dart';

const String _onlineBase = 'http://online.test';

const String _loginPath = '/api/v1/auth/login';
const String _registerPath = '/api/v1/devices/register';
const String _deleteAccountPath = '/api/v1/account';

const String _onlineTokenKey = 'online_auth_token';
const String _localTokenKey = 'local_auth_token';
const String _savedAddressKey = 'saved_local_address';

class _IdentitySetup {
  const _IdentitySetup(this.id, this.registrations);

  final String id;

  final List<Map<String, dynamic>> registrations;
}

/// Scripted http.Client keyed by "METHOD path". Unscripted requests get
/// 404 so a mis-scripted call fails fast instead of reaching the network.
class _ScriptedClient extends http.BaseClient {
  final List<http.Request> requests = <http.Request>[];

  final Map<String, List<Object>> _queues = <String, List<Object>>{};

  void json(String method, String path, Object body, [int status = 200]) {
    _enqueue(
      '$method $path',
      http.Response(jsonEncode(body), status, headers: <String, String>{
        'content-type': 'application/json',
      }),
    );
  }

  void fail(String method, String path, Object error) {
    _enqueue('$method $path', error);
  }

  int callsTo(String method, String path) => requests
      .where((http.Request r) => r.method == method && r.url.path == path)
      .length;

  void _enqueue(String key, Object step) {
    (_queues[key] ??= <Object>[]).add(step);
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request as http.Request);

    final key = '${request.method} ${request.url.path}';
    final queue = _queues[key];

    final step = (queue != null && queue.isNotEmpty)
        ? queue.removeAt(0)
        : http.Response('{}', 404, headers: <String, String>{
            'content-type': 'application/json',
          });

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

  late _ScriptedClient client;
  late int signedOutCalls;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    // ApiService, OnlineService and LaptopTrust all use
    // FlutterSecureStorage directly; the test VM needs an in-memory
    // platform implementation instead of the native channel.
    setUpSecureStorageMock();

    client = _ScriptedClient();
    signedOutCalls = 0;

    ApiService.simulateColdStartForTesting();
    ApiService.setHttpClientForTesting(client);
    ApiService.setBaseUrlsForTesting(online: _onlineBase);
    // No overrides: the real storage helpers run against the fake
    // platform, so the test reads what production wrote.
    ApiService.setSecureStorageForTesting();

    ApiService.onSignedOut = () {
      signedOutCalls++;
    };
  });

  tearDown(() {
    ApiService.onSignedOut = null;
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
  });

  Future<void> seedAccount(String accountId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('last_signed_in_online_user_id', accountId);
  }

  Future<void> seedOnlineToken(String token) {
    return const FlutterSecureStorage().write(
      key: _onlineTokenKey,
      value: token,
    );
  }

  /// State a successful pairing leaves behind: local token in secure
  /// storage + saved laptop address, as finishSecurePairing() writes.
  Future<void> seedLaptopPairing() async {
    ApiService.setAuthStateForTesting(localToken: 'local-a');

    await const FlutterSecureStorage().write(
      key: _localTokenKey,
      value: 'local-a',
    );

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_savedAddressKey, 'https://laptop.test');
  }

  Future<void> loginAs(String id) async {
    client.json('POST', _loginPath, <String, dynamic>{
      'token': 'online-$id',
      'phone_refresh_token': 'refresh-$id',
      'user': <String, dynamic>{'id': int.parse(id), 'email': 'u$id@x.test'},
    });

    final result = await ApiService.loginResult('u$id@x.test', 'pw');
    expect(result.isSuccess, isTrue);
  }

  /// Runs the production identity setup for [token] with a scripted
  /// registration transport. Returns the id and records every call.
  Future<_IdentitySetup> ensureId(
    String token, {
    int status = 201,
  }) async {
    final registrations = <Map<String, dynamic>>[];

    final id = await RelayService.ensurePhoneDeviceIdForTesting(
      token,
      post: (String token, String path, Map<String, dynamic> body) async {
        expect(path, _registerPath);
        registrations.add(<String, dynamic>{
          'token': token,
          ...body,
        });
        return http.Response('{}', status);
      },
    );

    return _IdentitySetup(id, registrations);
  }

  // ---------------------------------------------------------------
  // A. Normal logout
  // ---------------------------------------------------------------

  test('a normal sign-out keeps the account identity and the pairing',
      () async {
    await seedAccount('1');
    await PhoneDeviceIdentity.save('1', 'phone-a');
    await PhoneDeviceIdentity.save('2', 'phone-b');
    await seedLaptopPairing();
    await seedOnlineToken('online-1');

    await ApiService.clearSession();

    // The identity is still registered for the account ...
    expect(await PhoneDeviceIdentity.read('1'), 'phone-a');
    // ... and another account's identity is not touched by this logout.
    expect(await PhoneDeviceIdentity.read('2'), 'phone-b');

    // ... and so is the laptop pairing (logout is not revocation).
    expect(ApiService.localTokenForTesting, 'local-a');
    expect(
      await const FlutterSecureStorage().read(key: _localTokenKey),
      'local-a',
    );

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(_savedAddressKey), 'https://laptop.test');
    expect(signedOutCalls, 0);
  });

  // ---------------------------------------------------------------
  // B. Account switching
  // ---------------------------------------------------------------

  test('switching from account A to B never reuses A\'s identity', () async {
    await seedAccount('1');
    await PhoneDeviceIdentity.save('1', 'phone-a');

    await loginAs('2');

    // The relay path must register a NEW identity for B.
    final b = await ensureId('online-2');

    expect(b.id, isNot('phone-a'));
    expect(b.registrations, hasLength(1));
    expect(b.registrations.single['device_id'], b.id);
    expect(b.registrations.single['token'], 'online-2');

    // A's identity is preserved for when A comes back.
    expect(await PhoneDeviceIdentity.read('2'), b.id);
    expect(await PhoneDeviceIdentity.read('1'), 'phone-a');

    // The real revocation check now sends B's id, never A's.
    client.json('GET', '/api/v1/devices/${b.id}/revocation-check',
        <String, dynamic>{'revoked': false});
    await ApiService.checkRevocation();

    expect(
      client.requests.map((http.Request r) => r.url.path),
      contains('/api/v1/devices/${b.id}/revocation-check'),
    );
    expect(
      client.requests.where((http.Request r) => r.url.path.contains('phone-a')),
      isEmpty,
    );
  });

  test('signing back into A reuses A\'s identity, not B\'s', () async {
    await seedAccount('1');
    await PhoneDeviceIdentity.save('1', 'phone-a');

    await loginAs('2');
    final b = await ensureId('online-2');
    expect(b.id, isNot('phone-a'));

    await loginAs('1');
    final backToA = await ensureId('online-1');

    expect(backToA.id, 'phone-a');
    expect(backToA.registrations, isEmpty,
        reason: 'A already registered; no re-registration needed');
    expect(await PhoneDeviceIdentity.read('2'), b.id);

    // A did not inherit B's account association.
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('last_signed_in_online_user_id'), '1');
  });

  // ---------------------------------------------------------------
  // C. Confirmed revocation
  // ---------------------------------------------------------------

  test('a confirmed revocation clears only the current account\'s identity',
      () async {
    await seedAccount('1');
    await PhoneDeviceIdentity.save('1', 'phone-a');
    await PhoneDeviceIdentity.save('2', 'phone-b');
    await seedLaptopPairing();
    await seedOnlineToken('online-1');

    client.json(
        'GET', '/api/v1/devices/phone-a/revocation-check', <String, dynamic>{
      'revoked': true,
      'events': <String>['device_revoked'],
    });

    expect(await ApiService.checkRevocation(), isTrue);

    // The revoked account cannot silently reuse its identity.
    expect(await PhoneDeviceIdentity.read('1'), isNull);
    // Another account on the same phone is untouched.
    expect(await PhoneDeviceIdentity.read('2'), 'phone-b');

    // Pairing and credentials follow the existing sign-out semantics.
    expect(ApiService.localTokenForTesting, isNull);
    expect(
        await const FlutterSecureStorage().read(key: _localTokenKey), isNull);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(_savedAddressKey), isNull);
    expect(signedOutCalls, 1);
  });

  test('a 404 from revocation-check drops the current identity, not others',
      () async {
    // A 404 means the backend does not know this saved identity for this
    // account. The client cannot distinguish "revoked" from "pruned", so
    // the scoped value is forgotten (a fresh registration is cheap) but
    // another account's identity is never touched.
    await seedAccount('1');
    await PhoneDeviceIdentity.save('1', 'phone-a');
    await PhoneDeviceIdentity.save('2', 'phone-b');
    await seedLaptopPairing();
    await seedOnlineToken('online-1');

    client.json('GET', '/api/v1/devices/phone-a/revocation-check',
        <String, dynamic>{}, 404);

    expect(await ApiService.checkRevocation(), isTrue);
    expect(await PhoneDeviceIdentity.read('1'), isNull);
    expect(await PhoneDeviceIdentity.read('2'), 'phone-b');
    expect(ApiService.localTokenForTesting, isNull);
    expect(signedOutCalls, 1);
  });

  test('the next sign-in after revocation registers a fresh identity',
      () async {
    await seedAccount('1');
    await PhoneDeviceIdentity.save('1', 'phone-a');
    await seedOnlineToken('online-1');

    client.json('GET', '/api/v1/devices/phone-a/revocation-check',
        <String, dynamic>{'revoked': true});
    expect(await ApiService.checkRevocation(), isTrue);
    expect(await PhoneDeviceIdentity.read('1'), isNull);

    // Sign-in again: production registration runs again, with a new id.
    final fresh = await ensureId('online-1');

    expect(fresh.id, isNot('phone-a'));
    expect(fresh.registrations, hasLength(1));
    expect(await PhoneDeviceIdentity.read('1'), fresh.id);
  });

  // ---------------------------------------------------------------
  // D. Account deletion
  // ---------------------------------------------------------------

  test('a confirmed account deletion clears that account\'s identity',
      () async {
    await seedAccount('1');
    await PhoneDeviceIdentity.save('1', 'phone-a');
    await PhoneDeviceIdentity.save('2', 'phone-b');
    await seedLaptopPairing();
    await seedOnlineToken('online-1');

    client.json('DELETE', _deleteAccountPath, <String, dynamic>{}, 200);

    expect(await OnlineService.deleteAccount(), isTrue);

    expect(await PhoneDeviceIdentity.read('1'), isNull);
    expect(await PhoneDeviceIdentity.read('2'), 'phone-b');
    expect(ApiService.localTokenForTesting, isNull);
    expect(
        await const FlutterSecureStorage().read(key: _localTokenKey), isNull);
    expect(signedOutCalls, 1);
  });

  test('a failed deletion destroys nothing', () async {
    await seedAccount('1');
    await PhoneDeviceIdentity.save('1', 'phone-a');
    await seedLaptopPairing();
    await seedOnlineToken('online-1');

    client.json('DELETE', _deleteAccountPath, <String, dynamic>{}, 500);

    expect(await OnlineService.deleteAccount(), isFalse);

    expect(await PhoneDeviceIdentity.read('1'), 'phone-a');
    expect(ApiService.localTokenForTesting, 'local-a');
    expect(await const FlutterSecureStorage().read(key: _localTokenKey),
        'local-a');
    expect(signedOutCalls, 0);
  });

  // ---------------------------------------------------------------
  // E. Temporary failures
  // ---------------------------------------------------------------

  for (final Object failure in <Object>[
    http.Response('{}', 503),
    const SocketException('offline'),
    TimeoutException('slow'),
  ]) {
    final String label = failure is http.Response
        ? 'HTTP ${failure.statusCode}'
        : failure.runtimeType.toString();

    test('$label during revocation-check preserves identity and pairing',
        () async {
      await seedAccount('1');
      await PhoneDeviceIdentity.save('1', 'phone-a');
      await seedLaptopPairing();
      await seedOnlineToken('online-1');

      if (failure is http.Response) {
        client.json('GET', '/api/v1/devices/phone-a/revocation-check',
            <String, dynamic>{}, failure.statusCode);
      } else {
        client.fail(
          'GET',
          '/api/v1/devices/phone-a/revocation-check',
          failure,
        );
      }

      expect(await ApiService.checkRevocation(), isFalse);

      expect(await PhoneDeviceIdentity.read('1'), 'phone-a');
      expect(ApiService.localTokenForTesting, 'local-a');
      expect(
        await const FlutterSecureStorage().read(key: _localTokenKey),
        'local-a',
      );
      expect(signedOutCalls, 0);
    });
  }

  // ---------------------------------------------------------------
  // Foreign / legacy identities
  // ---------------------------------------------------------------

  test('another account\'s identity is never sent for the current account',
      () async {
    await seedAccount('2');
    await PhoneDeviceIdentity.save('1', 'phone-a');
    await seedOnlineToken('online-2');

    // No request at all: B has no identity, and A's must not be used.
    expect(await ApiService.checkRevocation(), isFalse);

    expect(client.requests, isEmpty);
    expect(signedOutCalls, 0);
    expect(await PhoneDeviceIdentity.read('1'), 'phone-a');
  });

  test('the legacy unscoped identity is never reused', () async {
    await seedAccount('1');

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(PhoneDeviceIdentity.legacyKey, 'phone-legacy');

    final result = await ensureId('online-1');

    expect(result.id, isNot('phone-legacy'));
    expect(result.registrations, hasLength(1));
    expect(await PhoneDeviceIdentity.read('1'), result.id);
    expect(prefs.getString(PhoneDeviceIdentity.legacyKey), isNull);
  });

  test('phone registration declares its device type', () async {
    // E-6 Option A: the backend's Basic limit counts laptop rows only,
    // so the class is declared in the register POST, never inferred. A
    // phone row registered without it would default to 'laptop' server
    // side and take the account's own laptop slot when Premium ends.
    await seedAccount('1');

    final setup = await ensureId('online-1');

    expect(setup.registrations, hasLength(1));
    final body = setup.registrations.single;
    expect(body['device_type'], 'phone');
    expect(body['device_name'], 'My Cloud phone');
    // The id declared in the body is the id the seam handed back, so
    // the row the backend types is the row this phone keeps.
    expect(body['device_id'], setup.id);
    expect(setup.id, startsWith('phone-'));
  });
}
