// test/local_renewal_test.dart
//
// Executes the REAL production local-session renewal code in
// lib/services/api_service.dart:
//
//   ApiService.renewLocalSession()
//     -> ApiService._renewLocalSessionOnce()
//        -> ApiService.refreshPhoneAccessToken()
//           -> ApiService._refreshPhoneAccessTokenOnce()
//     -> ApiService._handleUnauthorized()
//        -> ApiService._forceSignOut() / clearSession()
//
// No renewal logic is duplicated here. The only test-only pieces are:
//   * a scripted http.Client injected through
//     ApiService.setHttpClientForTesting (the existing networking
//     architecture's HttpPool seam),
//   * a Map-backed secure storage injected through
//     ApiService.setSecureStorageForTesting, so tests inspect the
//     actual values the production code writes and deletes,
//   * ApiService.resetRenewalStateForTesting / setAuthStateForTesting
//     so each test starts from a known state.
//
// Every scripted response is consumed in order, so `client.requests`
// is the exact number of HTTP calls production code made.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/phone_device_identity.dart';

import 'support/fake_secure_storage.dart';

/// Map-backed stand-in for flutter_secure_storage.
class _FakeSecureStore {
  final Map<String, String> values = <String, String>{};

  Future<String?> read(String key) async => values[key];

  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  Future<void> delete(String key) async {
    values.remove(key);
  }
}

/// Scripted http.Client. Each request consumes the next queued step;
/// a step is either an http.Response or an exception to throw. Every
/// request is recorded so tests can assert exact call counts.
class _ScriptedClient extends http.BaseClient {
  final List<http.Request> requests = <http.Request>[];

  final List<Object Function(http.Request)> _script =
      <Object Function(http.Request)>[];

  void respondJson(int status, Map<String, dynamic> body) {
    _script.add((_) => http.Response(
          jsonEncode(body),
          status,
          headers: <String, String>{'content-type': 'application/json'},
        ));
  }

  void respondRaw(int status, String body) {
    _script.add((_) => http.Response(
          body,
          status,
          headers: <String, String>{'content-type': 'application/json'},
        ));
  }

  void throwError(Object error) {
    _script.add((_) => error);
  }

  int callsTo(String path) =>
      requests.where((http.Request r) => r.url.path == path).length;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request as http.Request);

    if (_script.isEmpty) {
      throw StateError(
        'Unexpected HTTP request ${request.method} ${request.url}',
      );
    }

    final step = _script.removeAt(0);
    final result = step(request);

    if (result is Exception || result is Error) {
      throw result;
    }

    final response = result as http.Response;

    return http.StreamedResponse(
      Stream<List<int>>.fromIterable(<List<int>>[response.bodyBytes]),
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  }
}

const String _laptopBase = 'http://laptop.test';
const String _onlineBase = 'http://online.test';

const String _renewalPath = '/api/v1/auth/local-renewal';
const String _phoneRefreshPath = '/api/v1/auth/phone-refresh';

const String _localKey = 'local_auth_token';
const String _onlineKey = 'online_auth_token';
const String _refreshKey = 'phone_refresh_token';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _ScriptedClient client;
  late _FakeSecureStore store;
  late int unauthorizedCalls;
  late int signedOutCalls;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    // Production code outside ApiService (LaptopTrust.savePin(),
    // OnlineService.getToken()) uses FlutterSecureStorage directly, so
    // the platform interface needs an in-memory implementation instead
    // of the unregistered native channel.
    setUpSecureStorageMock();

    client = _ScriptedClient();
    store = _FakeSecureStore();

    unauthorizedCalls = 0;
    signedOutCalls = 0;

    ApiService.resetRenewalStateForTesting();
    ApiService.setAuthStateForTesting();
    ApiService.setBaseUrlsForTesting(laptop: _laptopBase, online: _onlineBase);
    ApiService.setHttpClientForTesting(client);
    // The pairing request uses its own certificate-pinned client; route
    // it through the same scripted transport so the real
    // finishSecurePairing() logic runs.
    ApiService.setPairingClientForTesting(client);
    ApiService.setSecureStorageForTesting(
      read: store.read,
      write: store.write,
      delete: store.delete,
    );

    ApiService.onUnauthorized = () {
      unauthorizedCalls++;
    };
    ApiService.onSignedOut = () {
      signedOutCalls++;
    };
  });

  tearDown(() {
    ApiService.onUnauthorized = null;
    ApiService.onSignedOut = null;
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
    ApiService.setPairingClientForTesting(null);
  });

  // -----------------------------------------------------------------
  // 1. Successful local renewal
  // -----------------------------------------------------------------

  group('successful local renewal', () {
    test('HTTP 200 saves the new local token in memory and secure storage',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access-old',
        localToken: 'local-old',
      );
      store.values[_localKey] = 'local-old';

      client.respondJson(200, <String, dynamic>{
        'local_token': 'local-new',
        'expires_at': '2027-01-01T00:00:00',
      });

      final LocalRenewalResult result = await ApiService.renewLocalSession();

      expect(result.success, isTrue);
      expect(result.kind, RenewalFailureKind.permanent); // default
      expect(ApiService.localTokenForTesting, 'local-new');
      expect(store.values[_localKey], 'local-new');

      // Exactly one HTTP request, to the renewal endpoint, with the
      // phone's online access token.
      expect(client.requests.length, 1);
      expect(client.requests.single.url.path, _renewalPath);
      expect(client.requests.single.method, 'POST');
      expect(
        client.requests.single.headers['Authorization'],
        'Bearer phone-access-old',
      );
    });

    test('a 200 without local_token is a permanent failure and clears nothing',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access',
        localToken: 'local-old',
      );
      store.values[_localKey] = 'local-old';

      client.respondJson(200, <String, dynamic>{'expires_at': 'x'});

      final LocalRenewalResult result = await ApiService.renewLocalSession();

      expect(result.success, isFalse);
      expect(result.kind, RenewalFailureKind.permanent);
      // The production code does not clear on this path; _handleUnauthorized
      // owns credential clearing.
      expect(ApiService.localTokenForTesting, 'local-old');
      expect(store.values[_localKey], 'local-old');
    });
  });

  // -----------------------------------------------------------------
  // 2. Expired phone access token -> refresh -> exactly one retry
  // -----------------------------------------------------------------

  group('expired phone access token', () {
    test('401 refreshes the phone token and retries renewal exactly once',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access-old',
        phoneRefreshToken: 'refresh-old',
        localToken: 'local-old',
      );
      store.values[_localKey] = 'local-old';
      store.values[_onlineKey] = 'phone-access-old';
      store.values[_refreshKey] = 'refresh-old';

      // 1) renewal -> 401 (access token expired)
      client.respondRaw(401, '{"detail":"token expired"}');
      // 2) phone-refresh -> 200 with rotated credentials
      client.respondJson(200, <String, dynamic>{
        'access_token': 'phone-access-new',
        'refresh_token': 'refresh-new',
      });
      // 3) renewal retry -> 200
      client.respondJson(200, <String, dynamic>{
        'local_token': 'local-after-refresh',
        'expires_at': '2027-01-01T00:00:00',
      });

      final LocalRenewalResult result = await ApiService.renewLocalSession();

      expect(result.success, isTrue);

      // Exact HTTP call accounting: one expiry, one refresh, one retry.
      expect(client.requests.length, 3);
      expect(client.callsTo(_renewalPath), 2); // exactly one retry
      expect(client.callsTo(_phoneRefreshPath), 1);
      expect(client.requests[1].url.path, _phoneRefreshPath);
      expect(client.requests[2].url.path, _renewalPath);

      // The retry used the NEW access token, not the expired one.
      expect(
        client.requests[2].headers['Authorization'],
        'Bearer phone-access-new',
      );

      // Rotated credentials were persisted.
      expect(ApiService.onlineTokenForTesting, 'phone-access-new');
      expect(ApiService.phoneRefreshTokenForTesting, 'refresh-new');
      expect(store.values[_onlineKey], 'phone-access-new');
      expect(store.values[_refreshKey], 'refresh-new');

      // New local token saved in memory and secure storage.
      expect(ApiService.localTokenForTesting, 'local-after-refresh');
      expect(store.values[_localKey], 'local-after-refresh');
    });

    test('a failed retry does not loop: 401 -> refresh -> 401 = permanent',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access-old',
        phoneRefreshToken: 'refresh-old',
        localToken: 'local-old',
      );
      store.values[_localKey] = 'local-old';

      client.respondRaw(401, '{}');
      client.respondJson(200, <String, dynamic>{
        'access_token': 'phone-access-new',
        'refresh_token': 'refresh-new',
      });
      client.respondRaw(401, '{}');

      final LocalRenewalResult result = await ApiService.renewLocalSession();

      expect(result.success, isFalse);
      expect(result.kind, RenewalFailureKind.permanent);
      expect(client.callsTo(_renewalPath), 2); // no third attempt
      expect(client.requests.length, 3);
    });
  });

  // -----------------------------------------------------------------
  // 3. Permanent device rejection clears the local token
  // -----------------------------------------------------------------

  group('permanent device rejection', () {
    for (final int status in <int>[403, 404]) {
      test('HTTP $status is permanent and clears local token + storage',
          () async {
        ApiService.setAuthStateForTesting(
          onlineToken: 'phone-access',
          phoneRefreshToken: 'refresh',
          localToken: 'local-old',
        );
        store.values[_localKey] = 'local-old';

        client.respondRaw(status, '{"code":"device_revoked"}');

        final bool retry = await ApiService.handleUnauthorizedForTesting();

        expect(retry, isFalse);
        expect(client.requests.length, 1);
        expect(client.requests.single.url.path, _renewalPath);

        expect(unauthorizedCalls, 1);
        expect(signedOutCalls, 0);

        // Credentials cleared in memory and in secure storage.
        expect(ApiService.localTokenForTesting, isNull);
        expect(store.values.containsKey(_localKey), isFalse);
      });
    }

    test('classified status codes are observable before _handleUnauthorized',
        () async {
      ApiService.setAuthStateForTesting(onlineToken: 'phone-access');

      client.respondRaw(403, '{"code":"device_revoked"}');
      final LocalRenewalResult forbidden =
          await ApiService.renewLocalSession();
      expect(forbidden.kind, RenewalFailureKind.permanent);
      expect(forbidden.statusCode, 403);
      expect(forbidden.code, 'device_revoked');

      ApiService.resetRenewalStateForTesting();
      client.respondRaw(404, '{"code":"unknown_device"}');
      final LocalRenewalResult notFound = await ApiService.renewLocalSession();
      expect(notFound.kind, RenewalFailureKind.permanent);
      expect(notFound.statusCode, 404);
      expect(notFound.code, 'unknown_device');
    });
  });

  // -----------------------------------------------------------------
  // 4. Temporary backend failures preserve credentials
  // -----------------------------------------------------------------

  group('temporary backend failures preserve credentials', () {
    final Map<String, void Function(_ScriptedClient)> cases =
        <String, void Function(_ScriptedClient)>{
      'HTTP 429': (_ScriptedClient c) => c.respondRaw(429, '{"detail":"slow"}'),
      'HTTP 500': (_ScriptedClient c) => c.respondRaw(500, '{"detail":"boom"}'),
      'HTTP 503': (_ScriptedClient c) =>
          c.respondRaw(503, '{"detail":"offline"}'),
      'network exception': (_ScriptedClient c) =>
          c.throwError(const SocketException('connection refused')),
      'timeout': (_ScriptedClient c) =>
          c.throwError(TimeoutException('simulated 15s timeout')),
    };

    cases.forEach((String label, void Function(_ScriptedClient) script) {
      test('$label keeps local token in memory and secure storage', () async {
        ApiService.setAuthStateForTesting(
          onlineToken: 'phone-access',
          localToken: 'local-old',
        );
        store.values[_localKey] = 'local-old';

        script(client);

        final bool retry = await ApiService.handleUnauthorizedForTesting();

        expect(retry, isFalse);
        expect(client.requests.length, 1);

        // Temporary: nothing cleared, no callback fired.
        expect(unauthorizedCalls, 0);
        expect(signedOutCalls, 0);
        expect(ApiService.localTokenForTesting, 'local-old');
        expect(store.values[_localKey], 'local-old');
      });
    });
  });

  // -----------------------------------------------------------------
  // 5. Concurrent renewal shares one in-flight operation
  // -----------------------------------------------------------------

  group('concurrent renewal', () {
    test('five simultaneous callers make exactly one HTTP renewal request',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access',
        localToken: 'local-old',
      );
      store.values[_localKey] = 'local-old';

      client.respondJson(200, <String, dynamic>{
        'local_token': 'local-concurrent',
        'expires_at': '2027-01-01T00:00:00',
      });

      final List<LocalRenewalResult> results =
          await Future.wait(<Future<LocalRenewalResult>>[
        ApiService.renewLocalSession(),
        ApiService.renewLocalSession(),
        ApiService.renewLocalSession(),
        ApiService.renewLocalSession(),
        ApiService.renewLocalSession(),
      ]);

      expect(results.length, 5);
      for (final LocalRenewalResult r in results) {
        expect(r.success, isTrue);
      }

      // The in-flight guard coalesced all five callers into one request.
      expect(client.callsTo(_renewalPath), 1);
      expect(ApiService.localTokenForTesting, 'local-concurrent');
      expect(store.values[_localKey], 'local-concurrent');
    });

    test('a later renewal after the first completes makes a new request',
        () async {
      ApiService.setAuthStateForTesting(onlineToken: 'phone-access');

      client.respondJson(200, <String, dynamic>{'local_token': 'local-1'});
      client.respondJson(200, <String, dynamic>{'local_token': 'local-2'});

      expect((await ApiService.renewLocalSession()).success, isTrue);
      expect((await ApiService.renewLocalSession()).success, isTrue);

      expect(client.callsTo(_renewalPath), 2);
      expect(ApiService.localTokenForTesting, 'local-2');
    });
  });

  // -----------------------------------------------------------------
  // 6. Phone refresh failure classification
  // -----------------------------------------------------------------

  group('phone refresh failure', () {
    test('temporary refresh failure (503) preserves every credential',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access-old',
        phoneRefreshToken: 'refresh-old',
        localToken: 'local-old',
      );
      store.values[_localKey] = 'local-old';
      store.values[_onlineKey] = 'phone-access-old';
      store.values[_refreshKey] = 'refresh-old';

      client.respondRaw(401, '{}'); // renewal: access token expired
      client.respondRaw(503, '{}'); // phone-refresh: backend unavailable

      final LocalRenewalResult result = await ApiService.renewLocalSession();

      expect(result.success, isFalse);
      expect(result.kind, RenewalFailureKind.temporary);

      // No retry is attempted when the refresh itself failed.
      expect(client.callsTo(_renewalPath), 1);
      expect(client.callsTo(_phoneRefreshPath), 1);

      expect(unauthorizedCalls, 0);
      expect(signedOutCalls, 0);
      expect(ApiService.localTokenForTesting, 'local-old');
      expect(ApiService.onlineTokenForTesting, 'phone-access-old');
      expect(ApiService.phoneRefreshTokenForTesting, 'refresh-old');
      expect(store.values[_localKey], 'local-old');
      expect(store.values[_onlineKey], 'phone-access-old');
      expect(store.values[_refreshKey], 'refresh-old');
    });

    test('temporary refresh failure (network) preserves every credential',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access-old',
        phoneRefreshToken: 'refresh-old',
        localToken: 'local-old',
      );
      store.values[_localKey] = 'local-old';

      client.respondRaw(401, '{}');
      client.throwError(const SocketException('offline'));

      final LocalRenewalResult result = await ApiService.renewLocalSession();

      expect(result.kind, RenewalFailureKind.temporary);
      expect(ApiService.localTokenForTesting, 'local-old');
      expect(store.values[_localKey], 'local-old');
      expect(unauthorizedCalls, 0);
      expect(signedOutCalls, 0);
    });

    test('definitive refresh rejection (401) signs out and clears everything',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access-old',
        phoneRefreshToken: 'refresh-old',
        localToken: 'local-old',
      );
      store.values[_localKey] = 'local-old';
      store.values[_onlineKey] = 'phone-access-old';
      store.values[_refreshKey] = 'refresh-old';

      client.respondRaw(401, '{}'); // renewal: access token expired
      client.respondRaw(401, '{}'); // phone-refresh: token refused

      final LocalRenewalResult result = await ApiService.renewLocalSession();

      expect(result.success, isFalse);
      expect(result.kind, RenewalFailureKind.permanent);

      // Existing sign-out behaviour fired exactly once.
      expect(signedOutCalls, 1);

      // Every credential cleared in memory and secure storage.
      expect(ApiService.localTokenForTesting, isNull);
      expect(ApiService.onlineTokenForTesting, isNull);
      expect(ApiService.phoneRefreshTokenForTesting, isNull);
      expect(store.values.containsKey(_localKey), isFalse);
      expect(store.values.containsKey(_onlineKey), isFalse);
      expect(store.values.containsKey(_refreshKey), isFalse);
    });
  });

  // -----------------------------------------------------------------
  // Guard: no online token, no request
  // -----------------------------------------------------------------

  group('missing phone access token', () {
    test('renewal fails permanently without any HTTP request', () async {
      ApiService.setAuthStateForTesting(localToken: 'local-old');
      store.values[_localKey] = 'local-old';

      final LocalRenewalResult result = await ApiService.renewLocalSession();

      expect(result.success, isFalse);
      expect(result.kind, RenewalFailureKind.permanent);
      expect(client.requests, isEmpty);
      expect(ApiService.localTokenForTesting, 'local-old');
    });
  });

  // -----------------------------------------------------------------
  // App-launch pairing check integrates renewal
  // -----------------------------------------------------------------

  group('hasValidLocalSession', () {
    test('expired local session is renewed and the probe retried once',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access',
        localToken: 'local-expired',
      );
      store.values[_localKey] = 'local-expired';

      // 1) startup probe -> 401 (local session expired)
      client.respondRaw(401, '{}');
      // 2) local renewal -> 200
      client.respondJson(200, <String, dynamic>{'local_token': 'local-renewed'});
      // 3) probe retry -> 200
      client.respondRaw(200, '{"status":"ok"}');

      final bool valid = await ApiService.hasValidLocalSession();

      expect(valid, isTrue);
      expect(client.callsTo('/api/v1/system/info'), 2);
      expect(client.callsTo(_renewalPath), 1);
      expect(ApiService.localTokenForTesting, 'local-renewed');
      expect(store.values[_localKey], 'local-renewed');
      // The retry used the NEW token, not the expired one.
      expect(
        client.requests.last.headers['Authorization'],
        'Bearer local-renewed',
      );
    });

    test('a 403 is not treated as renewable: no renewal request', () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access',
        localToken: 'local-1',
      );
      store.values[_localKey] = 'local-1';

      client.respondRaw(403, '{"code":"device_revoked"}');

      final bool valid = await ApiService.hasValidLocalSession();

      expect(valid, isFalse);
      expect(client.callsTo(_renewalPath), 0);
      // The connection screen owns the pairing path for a 403.
      expect(ApiService.localTokenForTesting, 'local-1');
    });
  });

  // -----------------------------------------------------------------
  // Local 401 retry helper (used by allowed-folder calls)
  // -----------------------------------------------------------------

  group('_retryOnceOnLocal401 via fetchAllowedFoldersResult', () {
    test('a 401 renews the LOCAL session and retries the request once',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access',
        localToken: 'local-expired',
      );
      store.values[_localKey] = 'local-expired';

      // 1) folders -> 401
      client.respondRaw(401, '{}');
      // 2) local renewal -> 200
      client.respondJson(200, <String, dynamic>{'local_token': 'local-renewed'});
      // 3) folders retry -> 200
      client.respondRaw(200, '[]');

      final result = await ApiService.fetchAllowedFoldersResult();

      expect(result.isSuccess, isTrue);
      expect(client.callsTo('/api/v1/folders/allowed'), 2);
      expect(client.callsTo(_renewalPath), 1);
      expect(ApiService.localTokenForTesting, 'local-renewed');
    });
  });

  // -----------------------------------------------------------------
  // Account switching must not inherit the previous pairing
  // -----------------------------------------------------------------

  group('account switching and laptop pairing', () {
    Future<void> seedAccount(String id) async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('last_signed_in_online_user_id', id);
    }

    Future<void> loginAs(String id) async {
      client.respondJson(200, <String, dynamic>{
        'token': 'online-$id',
        'phone_refresh_token': 'refresh-$id',
        'user': <String, dynamic>{'id': int.parse(id), 'email': 'u$id@x.test'},
      });
      final result = await ApiService.loginResult('u$id@x.test', 'pw');
      expect(result.isSuccess, isTrue);
    }

    test('a DIFFERENT account clears the previous laptop session and address',
        () async {
      await seedAccount('1');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('saved_local_address', 'http://laptop.test');

      ApiService.setAuthStateForTesting(
        onlineToken: 'online-1',
        localToken: 'local-of-account-1',
      );
      store.values[_localKey] = 'local-of-account-1';

      await loginAs('2');

      expect(ApiService.localTokenForTesting, isNull);
      expect(store.values.containsKey(_localKey), isFalse);
      expect(prefs.getString('saved_local_address'), isNull);
      expect(prefs.getString('last_signed_in_online_user_id'), '2');
    });

    test('the SAME account keeps its one-time laptop pairing', () async {
      await seedAccount('2');

      ApiService.setAuthStateForTesting(
        onlineToken: 'online-2',
        localToken: 'local-of-account-2',
      );
      store.values[_localKey] = 'local-of-account-2';

      await loginAs('2');

      expect(ApiService.localTokenForTesting, 'local-of-account-2');
      expect(store.values[_localKey], 'local-of-account-2');
    });
  });

  // -----------------------------------------------------------------
  // Revocation clears laptop access as well as the account session
  // -----------------------------------------------------------------

  group('device revocation', () {
    test('a revoked device clears the local token and signs out', () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'online-1',
        phoneRefreshToken: 'refresh-1',
        localToken: 'local-1',
      );
      store.values[_onlineKey] = 'online-1';
      store.values[_refreshKey] = 'refresh-1';
      store.values[_localKey] = 'local-1';

      final prefs = await SharedPreferences.getInstance();
      // The identity is account-bound; the check reads it for this account.
      await prefs.setString('last_signed_in_online_user_id', '1');
      await PhoneDeviceIdentity.save('1', 'phone-1');
      await prefs.setString('saved_local_address', 'http://laptop.test');

      // 404 from revocation-check = device/account gone.
      client.respondRaw(404, '{}');

      final bool revoked = await ApiService.checkRevocation();

      expect(revoked, isTrue);
      expect(signedOutCalls, 1);

      expect(ApiService.localTokenForTesting, isNull);
      expect(ApiService.onlineTokenForTesting, isNull);
      expect(store.values.containsKey(_localKey), isFalse);
      expect(store.values.containsKey(_onlineKey), isFalse);
      expect(prefs.getString('saved_local_address'), isNull);
    });
  });

  // -----------------------------------------------------------------
  // Revocation bookkeeping: absence of a device id and temporary
  // failures are NOT revocation, so the pairing must survive them.
  // -----------------------------------------------------------------

  group('revocation check bookkeeping', () {
    test('a missing device identity is not treated as revocation', () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'online-1',
        localToken: 'local-1',
      );
      store.values[_onlineKey] = 'online-1';
      store.values[_localKey] = 'local-1';

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('last_signed_in_online_user_id', '1');

      // No identity was ever registered for this account on this phone.
      final bool revoked = await ApiService.checkRevocation();

      expect(revoked, isFalse);
      expect(client.requests, isEmpty);
      expect(signedOutCalls, 0);
      expect(ApiService.localTokenForTesting, 'local-1');
      expect(store.values[_localKey], 'local-1');
      expect(store.values.containsKey(_onlineKey), isTrue);
    });

    test('a temporary revocation-check failure preserves the pairing',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'online-1',
        localToken: 'local-1',
      );
      store.values[_onlineKey] = 'online-1';
      store.values[_localKey] = 'local-1';

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('last_signed_in_online_user_id', '1');
      await PhoneDeviceIdentity.save('1', 'phone-1');

      client.respondRaw(503, '{}');

      final bool revoked = await ApiService.checkRevocation();

      expect(revoked, isFalse);
      expect(client.requests, isNotEmpty,
          reason: 'the check must actually reach the backend');
      expect(signedOutCalls, 0);
      expect(ApiService.localTokenForTesting, 'local-1');
      expect(store.values[_localKey], 'local-1');
      expect(store.values.containsKey(_onlineKey), isTrue);
    });

    test('a server-reported revocation clears the laptop pairing', () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'online-1',
        localToken: 'local-1',
      );
      store.values[_onlineKey] = 'online-1';
      store.values[_localKey] = 'local-1';

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('last_signed_in_online_user_id', '1');
      await PhoneDeviceIdentity.save('1', 'phone-1');
      await prefs.setString('saved_local_address', 'http://laptop.test');

      client.respondJson(200, <String, dynamic>{
        'revoked': true,
        'events': <String>['device_revoked'],
      });

      final bool revoked = await ApiService.checkRevocation();

      expect(revoked, isTrue);
      expect(signedOutCalls, 1);
      expect(ApiService.localTokenForTesting, isNull);
      expect(store.values.containsKey(_localKey), isFalse);
      expect(prefs.getString('saved_local_address'), isNull);

      // The revoked account's identity is forgotten too.
      expect(await PhoneDeviceIdentity.read('1'), isNull);
    });
  });

  // -----------------------------------------------------------------
  // clearSession() must NOT destroy the laptop pairing
  // -----------------------------------------------------------------

  group('clearSession() preserves laptop pairing', () {
    test('phone account session clears but local token survives', () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access',
        phoneRefreshToken: 'phone-refresh',
        localToken: 'local-paired',
      );
      store.values[_onlineKey] = 'phone-access';
      store.values[_refreshKey] = 'phone-refresh';
      store.values[_localKey] = 'local-paired';

      await ApiService.clearSession();

      // Account credentials are gone.
      expect(ApiService.onlineTokenForTesting, isNull);
      expect(ApiService.phoneRefreshTokenForTesting, isNull);
      expect(store.values.containsKey(_onlineKey), isFalse);
      expect(store.values.containsKey(_refreshKey), isFalse);

      // Laptop pairing is intact.
      expect(ApiService.localTokenForTesting, 'local-paired');
      expect(store.values.containsKey(_localKey), isTrue);
      expect(store.values[_localKey], 'local-paired');
    });

    test('login after clearSession keeps the old laptop pairing', () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access-old',
        phoneRefreshToken: 'phone-refresh-old',
        localToken: 'local-paired',
      );
      store.values[_onlineKey] = 'phone-access-old';
      store.values[_refreshKey] = 'phone-refresh-old';
      store.values[_localKey] = 'local-paired';

      await ApiService.clearSession();

      // clearSession() deliberately invalidates the app-wide HTTP pool
      // (HttpPool.invalidate), so a real app signs in through a fresh
      // client. Re-inject the scripted transport to stand in for it.
      ApiService.setHttpClientForTesting(client);

      // New sign-in: only account tokens change; local token untouched.
      client.respondJson(200, <String, dynamic>{
        'access_token': 'phone-access-new',
        'phone_refresh_token': 'phone-refresh-new',
        'user': <String, dynamic>{
          'id': 7,
          'email': 'u7@x.test',
        },
      });
      await ApiService.loginResult('u7@x.test', 'pw');

      expect(ApiService.onlineTokenForTesting, 'phone-access-new');
      expect(ApiService.localTokenForTesting, 'local-paired');
      expect(store.values[_localKey], 'local-paired');
    });
  });

  // -----------------------------------------------------------------
  // finishSecurePairing persistence
  //
  // finishSecurePairing() reads private pairing state (_pairBase,
  // _pairSessionId, etc.) that only startSecurePairing() populates. The
  // pairing screen covers the happy path end-to-end; here we verify the
  // persistence side effects that matter for Task 2.
  // -----------------------------------------------------------------

  // -----------------------------------------------------------------
  // hasValidLocalSession() temporary-failure flag
  // -----------------------------------------------------------------

  group('hasValidLocalSession() temporary failure flag', () {
    test('timeout sets lastLocalSessionCheckTemporary and preserves token',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access',
        localToken: 'local-expired',
      );
      store.values[_localKey] = 'local-expired';

      client.throwError(TimeoutException('simulated timeout'));

      final bool valid = await ApiService.hasValidLocalSession();

      expect(valid, isFalse);
      expect(ApiService.lastLocalSessionCheckTemporary, isTrue);
      // Pairing info is untouched — nothing was cleared.
      expect(ApiService.localTokenForTesting, 'local-expired');
      expect(store.values[_localKey], 'local-expired');
      expect(unauthorizedCalls, 0);
      expect(signedOutCalls, 0);
    });

    test('socket exception sets the temporary flag and preserves token', () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access',
        localToken: 'local-expired',
      );
      store.values[_localKey] = 'local-expired';

      client.throwError(const SocketException('connection refused'));

      final bool valid = await ApiService.hasValidLocalSession();

      expect(valid, isFalse);
      expect(ApiService.lastLocalSessionCheckTemporary, isTrue);
      expect(ApiService.localTokenForTesting, 'local-expired');
      expect(store.values[_localKey], 'local-expired');
      expect(unauthorizedCalls, 0);
      expect(signedOutCalls, 0);
    });

    test('successful check clears the temporary flag', () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access',
        localToken: 'local-ok',
      );
      store.values[_localKey] = 'local-ok';

      client.respondRaw(200, '{"status":"ok"}');

      final bool valid = await ApiService.hasValidLocalSession();

      expect(valid, isTrue);
      expect(ApiService.lastLocalSessionCheckTemporary, isFalse);
    });
  });

  // -----------------------------------------------------------------
  // hasValidLocalSession() preserves pairing on permanent but non-revoking
  // outcomes (401 after failed renewal does not clear token itself)
  // -----------------------------------------------------------------

  group('hasValidLocalSession() pairing preservation', () {
    test('renewal temporary failure preserves local token', () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access',
        localToken: 'local-1',
      );
      store.values[_localKey] = 'local-1';

      // probe -> 401; renewal -> 503 (temporary)
      client.respondRaw(401, '{}');
      client.respondRaw(503, '{}');

      final bool valid = await ApiService.hasValidLocalSession();

      expect(valid, isFalse);
      expect(ApiService.localTokenForTesting, 'local-1');
      expect(store.values[_localKey], 'local-1');
      expect(unauthorizedCalls, 0);
    });
  });

  // -----------------------------------------------------------------
  // Task 2: ApiService.init() restores pairing from secure storage
  // -----------------------------------------------------------------

  group('ApiService.init() restores pairing', () {
    test('restores local token, online token, and refresh token from secure storage',
        () async {
      store.values[_localKey] = 'local-paired';
      store.values[_onlineKey] = 'online-token';
      store.values[_refreshKey] = 'refresh-token';

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('saved_local_address', 'https://laptop.test');
      await prefs.setString('last_signed_in_online_user_id', '42');

      await ApiService.init();

      expect(ApiService.localTokenForTesting, 'local-paired');
      expect(ApiService.onlineTokenForTesting, 'online-token');
      expect(ApiService.phoneRefreshTokenForTesting, 'refresh-token');
    });

    test('empty secure storage leaves no pairing restored', () async {
      // No values in secure storage; prefs empty.
      await ApiService.init();

      expect(ApiService.localTokenForTesting, isNull);
      expect(ApiService.onlineTokenForTesting, isNull);
      expect(ApiService.phoneRefreshTokenForTesting, isNull);
      expect(ApiService.localAddress, isNull);
    });

    test('init() tolerates the String trial flag written by older builds',
        () async {
      // Regression: fetchSubscriptionStatus used setString for this flag,
      // while init() reads it with getBool - which throws a type cast on
      // Android and aborts the whole startup. An already-affected install
      // must still start.
      SharedPreferences.setMockInitialValues(<String, Object>{
        'subscription_is_trial': 'true',
      });

      await ApiService.init();

      expect(ApiService.subscriptionIsTrial, isTrue);
    });
  });

  // -----------------------------------------------------------------
  // Task 7: handleDeletedAccount() clears laptop pairing
  // -----------------------------------------------------------------

  group('handleDeletedAccount() clears laptop pairing', () {
    test('clears local token, local address, online tokens, signs out',
        () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'online-1',
        phoneRefreshToken: 'refresh-1',
        localToken: 'local-1',
      );
      store.values[_onlineKey] = 'online-1';
      store.values[_refreshKey] = 'refresh-1';
      store.values[_localKey] = 'local-1';

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('saved_local_address', 'http://laptop.test');
      await prefs.setString('last_signed_in_online_user_id', '1');
      await PhoneDeviceIdentity.save('1', 'phone-1');

      await ApiService.handleDeletedAccount();

      expect(signedOutCalls, 1);

      // Every credential cleared in memory and secure storage.
      expect(ApiService.localTokenForTesting, isNull);
      expect(ApiService.onlineTokenForTesting, isNull);
      expect(ApiService.phoneRefreshTokenForTesting, isNull);
      expect(store.values.containsKey(_localKey), isFalse);
      expect(store.values.containsKey(_onlineKey), isFalse);
      expect(store.values.containsKey(_refreshKey), isFalse);
      expect(prefs.getString('saved_local_address'), isNull);

      // The deleted account's device identity must not be reused.
      expect(await PhoneDeviceIdentity.read('1'), isNull);
    });
  });

  // -----------------------------------------------------------------
  // Task 1/2: finishSecurePairing() persistence side effects
  // -----------------------------------------------------------------

  group('finishSecurePairing() persistence', () {
    // finishSecurePairing() binds the pairing record to the signed-in
    // account, so these tests need one. Before Recovery Step 5 this
    // group did not need it and only set an online token.
    setUp(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('last_signed_in_online_user_id', 'account-1');
    });

    test('writes local token to secure storage, saves address, sets connection mode',
        () async {
      ApiService.setAuthStateForTesting(onlineToken: 'online-token');

      ApiService.setPairingStateForTesting(
        base: 'https://laptop.test',
        sessionId: 'sess-1',
        fingerprint: 'aa' * 32,
        expectedCode: '123456',
      );

      // pair -> 200 with local token and matching cert fingerprint
      client.respondJson(200, <String, dynamic>{
        'local_token': 'new-local-token',
        'cert_sha256': 'aa' * 32,
      });

      final bool success = await ApiService.finishSecurePairing('123456');

      expect(success, isTrue);
      expect(ApiService.localTokenForTesting, 'new-local-token');
      expect(store.values[_localKey], 'new-local-token');
      expect(ApiService.localAddress, 'https://laptop.test');
      expect(ApiService.connectionMode, 'local');
      expect(ApiService.isConnected, isTrue);
    });

    test('mismatched pairing code fails and persists nothing', () async {
      ApiService.setAuthStateForTesting(onlineToken: 'online-token');

      ApiService.setPairingStateForTesting(
        base: 'https://laptop.test',
        sessionId: 'sess-1',
        fingerprint: 'aa' * 32,
        expectedCode: '123456',
      );

      // The code check happens before any HTTP request.
      final bool success = await ApiService.finishSecurePairing('000000');

      expect(success, isFalse);
      expect(ApiService.localTokenForTesting, isNull);
      expect(store.values.containsKey(_localKey), isFalse);
      expect(client.requests, isEmpty);
    });

    test('laptop returns no local_token is a permanent failure and persists nothing',
        () async {
      ApiService.setAuthStateForTesting(onlineToken: 'online-token');

      ApiService.setPairingStateForTesting(
        base: 'https://laptop.test',
        sessionId: 'sess-1',
        fingerprint: 'aa' * 32,
        expectedCode: '123456',
      );

      client.respondJson(200, <String, dynamic>{'expires_at': 'x'});

      final bool success = await ApiService.finishSecurePairing('123456');

      expect(success, isFalse);
      expect(ApiService.localTokenForTesting, isNull);
      expect(store.values.containsKey(_localKey), isFalse);
    });
  });

  // -----------------------------------------------------------------
  // Task 4: temporary failures do not destroy pairing (scope coverage)
  // -----------------------------------------------------------------

  group('temporary failures preserve full pairing state', () {
    for (final int status in <int>[429, 500, 503]) {
      test('HTTP $status during renewal preserves all credentials', () async {
        ApiService.setAuthStateForTesting(
          onlineToken: 'phone-access',
          phoneRefreshToken: 'refresh-token',
          localToken: 'local-paired',
        );
        store.values[_localKey] = 'local-paired';
        store.values[_onlineKey] = 'phone-access';
        store.values[_refreshKey] = 'refresh-token';

        client.respondRaw(status, '{"detail":"slow"}');

        final bool retry = await ApiService.handleUnauthorizedForTesting();

        expect(retry, isFalse);
        expect(unauthorizedCalls, 0);
        expect(signedOutCalls, 0);
        expect(ApiService.localTokenForTesting, 'local-paired');
        expect(ApiService.onlineTokenForTesting, 'phone-access');
        expect(ApiService.phoneRefreshTokenForTesting, 'refresh-token');
        expect(store.values[_localKey], 'local-paired');
        expect(store.values[_onlineKey], 'phone-access');
        expect(store.values[_refreshKey], 'refresh-token');
      });
    }

    test('SocketException during renewal preserves all credentials', () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access',
        phoneRefreshToken: 'refresh-token',
        localToken: 'local-paired',
      );
      store.values[_localKey] = 'local-paired';

      client.throwError(const SocketException('connection refused'));

      final bool retry = await ApiService.handleUnauthorizedForTesting();

      expect(retry, isFalse);
      expect(unauthorizedCalls, 0);
      expect(signedOutCalls, 0);
      expect(ApiService.localTokenForTesting, 'local-paired');
      expect(store.values[_localKey], 'local-paired');
    });

    test('TimeoutException during renewal preserves all credentials', () async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'phone-access',
        phoneRefreshToken: 'refresh-token',
        localToken: 'local-paired',
      );
      store.values[_localKey] = 'local-paired';

      client.throwError(TimeoutException('simulated timeout'));

      final bool retry = await ApiService.handleUnauthorizedForTesting();

      expect(retry, isFalse);
      expect(unauthorizedCalls, 0);
      expect(signedOutCalls, 0);
      expect(ApiService.localTokenForTesting, 'local-paired');
      expect(store.values[_localKey], 'local-paired');
    });
  });
}
