// test/persistent_pairing_test.dart
//
// Regression tests for the persistent-pairing contract:
//
//   * A temporary HTTP failure from the laptop (5xx / 429 / 408) must NOT
//     be reported as "this phone is not paired". It maps to the existing
//     temporary verification state instead.
//   * A 401 whose local-session renewal fails temporarily is also
//     temporary, and the local token + secure storage are preserved.
//   * A confirmed revocation/invalidation (renewal 403/404) is permanent
//     and clears the local session credentials.
//
// The production code under test is ApiService.hasValidLocalSession(),
// ApiService._handleUnauthorized() and ApiService.renewLocalSession().

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/api_service.dart';

import 'support/fake_secure_storage.dart';

const String _laptopBase = 'http://192.168.1.50:8000';
const String _onlineBase = 'http://online.test';

const String _infoPath = '/api/v1/system/info';
const String _renewalPath = '/api/v1/auth/local-renewal';

const Map<String, dynamic> _systemInfo = <String, dynamic>{
  'service': 'j-cloud-laptop',
  'hostname': 'DESKTOP-TEST',
};

/// Minimal scripted client: one queue per path, replayed when exhausted,
/// and an unexpected path answers 404 instead of hanging.
class _ScriptedClient extends http.BaseClient {
  final Map<String, List<Object>> _queues = <String, List<Object>>{};
  final Map<String, Object> _last = <String, Object>{};
  final Map<String, http.Response> _fallbacks = <String, http.Response>{};

  final List<http.Request> requests = <http.Request>[];

  /// Used only when the test never scripted a response for [path].
  void fallback(String path, int code) {
    _fallbacks[path] = http.Response(
      '{"detail":"scripted fallback"}',
      code,
      headers: const <String, String>{'content-type': 'application/json'},
    );
  }

  void reply(String path, Object response) {
    (_queues[path] ??= <Object>[]).add(response);
  }

  void status(String path, int code) {
    reply(
      path,
      http.Response(
        '{"detail":"scripted"}',
        code,
        headers: const <String, String>{'content-type': 'application/json'},
      ),
    );
  }

  void ok(String path, Map<String, dynamic> body) {
    reply(
      path,
      http.Response(
        jsonEncode(body),
        200,
        headers: const <String, String>{'content-type': 'application/json'},
      ),
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request as http.Request);

    final path = request.url.path;
    final queue = _queues[path];

    if (queue != null && queue.isNotEmpty) {
      _last[path] = queue.removeAt(0);
    }

    final step = _last[path];

    if (step is Exception) throw step;

    final response = step as http.Response? ??
        _fallbacks[path] ??
        http.Response('{}', 404, headers: const <String, String>{});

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
  late List<String> secureDeletes;
  late bool unauthorizedFired;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'saved_local_address': _laptopBase,
      'online_backend_address': _onlineBase,
    });

    setUpSecureStorageMock();

    client = _ScriptedClient();
    // During a laptop outage its renewal endpoint is unavailable too. Tests
    // that need a specific renewal answer script one explicitly.
    client.fallback(_renewalPath, 503);
    secureDeletes = <String>[];
    unauthorizedFired = false;

    ApiService.resetRenewalStateForTesting();
    ApiService.setAuthStateForTesting(
      onlineToken: 'online-access-token',
      localToken: 'local-session-token',
    );
    ApiService.setHttpClientForTesting(client);
    ApiService.setSecureStorageForTesting(
      read: (String key) async => null,
      write: (String key, String value) async {},
      delete: (String key) async => secureDeletes.add(key),
    );
    ApiService.simulateColdStartForTesting();
    ApiService.setBaseUrlsForTesting(laptop: _laptopBase, online: _onlineBase);
    ApiService.setLocalAddressForTesting(_laptopBase);
    ApiService.setAuthStateForTesting(
      onlineToken: 'online-access-token',
      localToken: 'local-session-token',
    );
    ApiService.onUnauthorized = () => unauthorizedFired = true;
  });

  tearDown(() {
    ApiService.onUnauthorized = null;
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
    ApiService.setBaseUrlsForTesting();
    ApiService.setLocalAddressForTesting(null);
  });

  group('Temporary laptop failures are not lost pairing', () {
    for (final int code in <int>[500, 502, 503, 504, 429, 408, 425]) {
      test('system/info $code → temporary, credentials preserved', () async {
        client.status(_infoPath, code);

        expect(await ApiService.hasValidLocalSession(), isFalse);
        expect(ApiService.lastLocalSessionCheckTemporary, isTrue);
        expect(ApiService.localTokenForTesting, 'local-session-token');
        expect(secureDeletes, isEmpty);
        expect(unauthorizedFired, isFalse);
      });
    }

    test('401 with a temporary renewal failure → temporary', () async {
      client
        ..status(_infoPath, 401)
        ..status(_renewalPath, 503);

      expect(await ApiService.hasValidLocalSession(), isFalse);
      expect(ApiService.lastLocalSessionCheckTemporary, isTrue);
      expect(ApiService.localTokenForTesting, 'local-session-token');
      expect(secureDeletes, isEmpty);
      expect(unauthorizedFired, isFalse);
      // The renewal request really ran; this is the production 401 path.
      expect(
        client.requests.where((http.Request r) => r.url.path == _renewalPath),
        isNotEmpty,
      );
    });

    test('503 triggers the existing renewal flow and recovers', () async {
      client
        ..status(_infoPath, 503)
        ..ok(_renewalPath, <String, dynamic>{
          'local_token': 'renewed-local-token',
          'expires_at': '2026-12-31T00:00:00',
        })
        ..ok(_infoPath, _systemInfo);

      expect(await ApiService.hasValidLocalSession(), isTrue);
      expect(ApiService.lastLocalSessionCheckTemporary, isFalse);
      expect(ApiService.localTokenForTesting, 'renewed-local-token');
      expect(secureDeletes, isEmpty);
      expect(
        client.requests.where((http.Request r) => r.url.path == _renewalPath),
        hasLength(1),
      );
    });

    test('503 with a temporary renewal failure stays temporary', () async {
      client
        ..status(_infoPath, 503)
        ..status(_renewalPath, 503);

      expect(await ApiService.hasValidLocalSession(), isFalse);
      expect(ApiService.lastLocalSessionCheckTemporary, isTrue);
      expect(ApiService.localTokenForTesting, 'local-session-token');
      expect(secureDeletes, isEmpty);
    });

    for (final int code in <int>[408, 425]) {
      test('renewal $code is a temporary failure', () async {
        client
          ..status(_infoPath, 503)
          ..status(_renewalPath, code);

        expect(await ApiService.hasValidLocalSession(), isFalse);
        expect(ApiService.lastLocalSessionCheckTemporary, isTrue);
        expect(ApiService.localTokenForTesting, 'local-session-token');
        expect(secureDeletes, isEmpty);
        expect(unauthorizedFired, isFalse);
      });
    }

    test('503 with a revoked renewal verdict is permanent', () async {
      client
        ..status(_infoPath, 503)
        ..status(_renewalPath, 403);

      expect(await ApiService.hasValidLocalSession(), isFalse);
      expect(ApiService.lastLocalSessionCheckTemporary, isFalse);
      expect(ApiService.localTokenForTesting, isNull);
      expect(secureDeletes, contains('local_auth_token'));
    });

    test('401 with a network exception during renewal → temporary', () async {
      client
        ..status(_infoPath, 401)
        ..reply(_renewalPath, const SocketException('renewal offline'));

      expect(await ApiService.hasValidLocalSession(), isFalse);
      expect(ApiService.lastLocalSessionCheckTemporary, isTrue);
      expect(ApiService.localTokenForTesting, 'local-session-token');
      expect(secureDeletes, isEmpty);
    });
  });

  group('Permanent answers still win', () {
    test('200 → paired, not temporary', () async {
      client.ok(_infoPath, _systemInfo);

      expect(await ApiService.hasValidLocalSession(), isTrue);
      expect(ApiService.lastLocalSessionCheckTemporary, isFalse);
      expect(secureDeletes, isEmpty);
    });

    test('403 → not paired/permanent, no renewal', () async {
      client.status(_infoPath, 403);

      expect(await ApiService.hasValidLocalSession(), isFalse);
      expect(ApiService.lastLocalSessionCheckTemporary, isFalse);
      expect(
        client.requests.where((http.Request r) => r.url.path == _renewalPath),
        isEmpty,
      );
    });

    test('401 with renewal 403 → permanent, local session cleared', () async {
      client
        ..status(_infoPath, 401)
        ..status(_renewalPath, 403);

      expect(await ApiService.hasValidLocalSession(), isFalse);
      expect(ApiService.lastLocalSessionCheckTemporary, isFalse);
      expect(ApiService.localTokenForTesting, isNull);
      expect(secureDeletes, contains('local_auth_token'));
      expect(unauthorizedFired, isTrue);
    });

    test('401 with renewal 404 → permanent, local session cleared', () async {
      client
        ..status(_infoPath, 401)
        ..status(_renewalPath, 404);

      expect(await ApiService.hasValidLocalSession(), isFalse);
      expect(ApiService.lastLocalSessionCheckTemporary, isFalse);
      expect(ApiService.localTokenForTesting, isNull);
      expect(secureDeletes, contains('local_auth_token'));
    });
  });
}
