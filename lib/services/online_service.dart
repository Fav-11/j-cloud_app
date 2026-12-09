// lib/services/online_service.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'api_service.dart';
import 'http_pool.dart';
import '../models/api_result.dart';
import '../models/push_notification_policy.dart';
import '../utils/app_log.dart';

class DeviceRevokeBatchResult {
  final List<String> revoked;
  final List<String> alreadyRevoked;

  const DeviceRevokeBatchResult({
    required this.revoked,
    required this.alreadyRevoked,
  });

  /// Every device the call covered: the ones revoked now plus the ones
  /// that were already revoked.
  int get total => revoked.length + alreadyRevoked.length;
}

/// Result of initializing a Paystack transaction.
///
/// The Online Backend decides the price; the client only sends the
/// plan name. The `reference` is retained so the client can later
/// ask the backend to verify the payment of that exact reference.
class PaymentInitResult {
  final String authorizationUrl;
  final String reference;
  final String planName;

  const PaymentInitResult({
    required this.authorizationUrl,
    required this.reference,
    required this.planName,
  });
}

/// Result of asking the Online Backend to verify a payment.
///
/// The backend is the sole source of truth: it queries Paystack
/// directly, validates the payment, proves ownership by email match
/// and applies entitlement. This object only mirrors its answer.
class PaymentVerifyResult {
  /// True when the backend confirmed the payment was successful.
  final bool verified;

  /// True when the caller was authenticated and the payment belongs
  /// to this account. False means the reference does not belong to
  /// the signed-in user, or the session was rejected.
  final bool authenticated;

  /// Plan reported by the backend's subscription state (e.g. Premium).
  final String plan;

  /// Subscription status reported by the backend (e.g. active).
  final String subscriptionStatus;

  /// Human-readable, safe message for display.
  final String message;

  /// True when the backend confirmed the payment but withheld the
  /// entitlement because the account email is not verified. The
  /// confirmed payment is preserved for reconciliation, not lost.
  final bool emailVerificationRequired;

  /// True when THIS call applied the entitlement. False on an
  /// already-applied reference: reconciliation is idempotent.
  final bool appliedNow;

  const PaymentVerifyResult({
    required this.verified,
    required this.authenticated,
    required this.plan,
    required this.subscriptionStatus,
    required this.message,
    this.emailVerificationRequired = false,
    this.appliedNow = false,
  });

  factory PaymentVerifyResult.success({
    required String plan,
    required String subscriptionStatus,
  }) {
    return PaymentVerifyResult(
      verified: true,
      authenticated: true,
      plan: plan,
      subscriptionStatus: subscriptionStatus,
      message: 'Payment confirmed. Your plan is active.',
    );
  }

  factory PaymentVerifyResult.failed({String? message}) {
    return PaymentVerifyResult(
      verified: false,
      authenticated: true,
      plan: '',
      subscriptionStatus: '',
      message: message ??
          'We have not confirmed your payment yet. '
              'If you were charged, it will appear shortly.',
    );
  }

  /// The payment is confirmed and belongs to this account, but the
  /// backend requires email verification before applying it.
  factory PaymentVerifyResult.requiresEmailVerification({String? message}) {
    return PaymentVerifyResult(
      verified: false,
      authenticated: true,
      plan: '',
      subscriptionStatus: '',
      message: message ??
          'Verify your email address to apply this payment. '
              'Your payment is safe.',
      emailVerificationRequired: true,
    );
  }

  /// Reconciliation outcome. [applied] is false when a late webhook
  /// had already applied the same reference.
  factory PaymentVerifyResult.reconciled({
    required String plan,
    required String subscriptionStatus,
    required bool applied,
  }) {
    return PaymentVerifyResult(
      verified: true,
      authenticated: true,
      plan: plan,
      subscriptionStatus: subscriptionStatus,
      message: applied
          ? 'Payment confirmed. Your plan is active.'
          : 'This payment was already applied. Your plan is up to date.',
      appliedNow: applied,
    );
  }

  factory PaymentVerifyResult.notAuthenticated({String? message}) {
    return PaymentVerifyResult(
      verified: false,
      authenticated: false,
      plan: '',
      subscriptionStatus: '',
      message: message ?? 'That payment does not belong to your account.',
    );
  }

  factory PaymentVerifyResult.unreachable({String? message}) {
    return PaymentVerifyResult(
      verified: false,
      authenticated: true,
      plan: '',
      subscriptionStatus: '',
      message: message ??
          'Could not reach My Cloud to confirm your payment. '
              'Please check your connection and try again.',
    );
  }

  factory PaymentVerifyResult.invalidReference({String? message}) {
    return PaymentVerifyResult(
      verified: false,
      authenticated: true,
      plan: '',
      subscriptionStatus: '',
      message:
          message ?? 'A payment reference is required to confirm your payment.',
    );
  }
}

class OnlineService {
  // ------------------------------------------------------------
  // BASE URL - ONE AUTHORITY
  // ------------------------------------------------------------
  //
  // This class used to hold its own copy of the online backend
  // address. ApiService also holds one, loads an override from the
  // 'online_backend_address' preference during init(), and rewrites
  // it in setOnlineBackendAddress(). None of that was visible here,
  // so the two could silently point at different servers - login
  // going to one, billing to the other.
  //
  // There is now exactly one authority (ApiService) and this getter
  // forwards to it. Every '$_onlineBaseUrl/...' below is unchanged.
  static String get _onlineBaseUrl => ApiService.onlineBaseUrl;

  // Narrow B1 surface: existing JWT refresh, fresh phone proof on each attempt.
  static Future<Map<String, dynamic>?> pushB1(
      String operation, Map<String, dynamic> fields,
      {int? expectedOwner}) async {
    const allowed = {'enroll', 'confirm', 'disable', 'test', 'status'};
    if (!allowed.contains(operation)) return null;
    final base = _onlineBaseUrl.replaceFirst(RegExp(r'/+$'), '');
    final uri = Uri.tryParse(base);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    try {
      final response = await _sendWithRefresh((token) async {
        if (_onlineBaseUrl.replaceFirst(RegExp(r'/+$'), '') != base ||
            (expectedOwner != null &&
                PushNotificationPolicy.tokenOwner(token) != expectedOwner)) {
          return http.Response('{}', 409);
        }
        final refresh = await _getRefreshToken();
        if (refresh == null) return http.Response('{}', 409);
        final client = http.Client();
        try {
          final request = http.Request(
              'POST', Uri.parse('$base/api/v1/notifications/b1/$operation'))
            ..followRedirects = false
            ..headers.addAll(_headers(token))
            ..body = jsonEncode({...fields, 'refresh_token': refresh});
          final stream = await client.send(request).timeout(_typedTimeout);
          return await http.Response.fromStream(stream).timeout(_typedTimeout);
        } finally {
          client.close();
        }
      });
      if (response == null || response.statusCode != 200) return null;
      final value = jsonDecode(response.body);
      return value is Map<String, dynamic> ? value : null;
    } catch (_) {
      return null;
    }
  }

  static const String _tokenKey = 'online_auth_token';

  /// Keystore key for the phone refresh token. Must match
  /// ApiService._secureRefreshToken.
  static const String _refreshTokenKey = 'phone_refresh_token';

  // ------------------------------------------------------------
  // TOKEN STORAGE
  // ------------------------------------------------------------
  //
  // The online token lives in the platform keystore - the SAME store
  // and the SAME key ApiService uses when it logs in. Previously this
  // class read/wrote SharedPreferences while ApiService wrote to the
  // keystore, so getToken() always came back null for a signed-in user
  // (breaking profile, devices, payment verification and logout).
  //
  // A legacy SharedPreferences value is migrated across on first read,
  // so an already-logged-in user is not signed out by this change.
  static const FlutterSecureStorage _secureStorage = FlutterSecureStorage();

  static Future<String?> getToken() async {
    try {
      final secureValue = await _secureStorage.read(key: _tokenKey);

      if (secureValue != null && secureValue.isNotEmpty) {
        return secureValue;
      }

      // One-time migration: adopt a pre-existing SharedPreferences
      // token, then remove the plain-text copy.
      final prefs = await SharedPreferences.getInstance();

      final legacyValue = prefs.getString(_tokenKey);

      if (legacyValue != null && legacyValue.isNotEmpty) {
        await _secureStorage.write(key: _tokenKey, value: legacyValue);
        await prefs.remove(_tokenKey);
        return legacyValue;
      }

      return null;
    } catch (e) {
      if (kDebugMode) {
        print('OnlineService getToken error: $e');
      }
      return null;
    }
  }

  /// Reads the phone refresh token from the keystore.
  ///
  /// ApiService writes this on login, on register and on every
  /// successful rotation, so the keystore always holds the live value.
  static Future<String?> _getRefreshToken() async {
    try {
      final secureValue = await _secureStorage.read(key: _refreshTokenKey);

      if (secureValue != null && secureValue.isNotEmpty) {
        return secureValue;
      }

      // Same one-time migration as the access token.
      final prefs = await SharedPreferences.getInstance();

      final legacyValue = prefs.getString(_refreshTokenKey);

      if (legacyValue != null && legacyValue.isNotEmpty) {
        await _secureStorage.write(key: _refreshTokenKey, value: legacyValue);
        await prefs.remove(_refreshTokenKey);
        return legacyValue;
      }

      return null;
    } catch (e) {
      if (kDebugMode) {
        print('OnlineService refresh token read error: $e');
      }
      return null;
    }
  }

  static Future<void> saveToken(String token) async {
    try {
      await _secureStorage.write(key: _tokenKey, value: token);
    } catch (e) {
      if (kDebugMode) {
        print('OnlineService saveToken error: $e');
      }
    }
  }

  static Future<void> clearToken() async {
    try {
      await _secureStorage.delete(key: _tokenKey);
    } catch (e) {
      if (kDebugMode) {
        print('OnlineService clearToken error: $e');
      }
    }

    // Also clear any legacy plain-text copy.
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_tokenKey);
    } catch (_) {
      // best effort
    }
  }

  /// Extracts a safe, user-facing message from a backend error body.
  ///
  /// The Online Backend returns {"detail": "..."} on failure. We use
  /// that detail verbatim only when it is a plain sentence; anything
  /// unexpected falls back to a generic message. Never surfaces raw
  /// exception text, stack traces or internal identifiers.
  static String _safeDetail(
    String body, {
    String fallback = 'Something went wrong. Please try again.',
  }) {
    try {
      final decoded = jsonDecode(body);

      if (decoded is Map<String, dynamic>) {
        final detail = decoded['detail'];

        if (detail is String && detail.trim().isNotEmpty) {
          return detail.trim();
        }

        // Coded errors: {"detail": {"code": ..., "message": ...}}.
        if (detail is Map) {
          final message = detail['message'];

          if (message is String && message.trim().isNotEmpty) {
            return message.trim();
          }
        }
      }
    } catch (_) {
      // Body was not JSON, or not the shape we expect.
    }

    return fallback;
  }

  /// Ends this phone's refresh session on the Online Backend,
  /// then clears all local phone-account credentials.
  ///
  /// The laptop pairing is NOT affected.
  ///
  /// Best effort: if the network call fails, local credentials
  /// are still cleared so the user is logged out on this device.
  static Future<bool> logout() async {
    // Both credentials live in the keystore. This method used to read
    // them out of SharedPreferences, which returns null for every user
    // whose tokens had already migrated - so the request was skipped,
    // the server session was never revoked, and logout only appeared
    // to work because the local clear at the bottom still ran.
    final token = await getToken();
    final refreshToken = await _getRefreshToken();

    var serverRevoked = false;

    if (token != null && token.isNotEmpty) {
      try {
        final res = await _pooled
            .post(
              Uri.parse('$_onlineBaseUrl/api/v1/auth/logout'),
              headers: _headers(token),
              body: jsonEncode({
                'refresh_token': refreshToken,
              }),
            )
            .timeout(_typedTimeout);

        serverRevoked = res.statusCode == 200;

        if (kDebugMode) {
          print('LOGOUT STATUS: ${res.statusCode}');
          print('LOGOUT RESPONSE: ${res.body}');
        }
      } catch (e) {
        if (kDebugMode) {
          print('OnlineService logout error: $e');
        }
      }
    }

    await ApiService.clearSession();
    await clearToken();

    return serverRevoked;
  }

  /// Ends every phone refresh session for this account.
  ///
  /// Laptop pairings are NOT affected.
  static Future<bool> logoutAll() async {
    final token = await getToken();

    var serverRevoked = false;

    if (token != null && token.isNotEmpty) {
      try {
        final res = await _pooled
            .post(
              Uri.parse('$_onlineBaseUrl/api/v1/auth/logout-all'),
              headers: _headers(token),
            )
            .timeout(_typedTimeout);

        serverRevoked = res.statusCode == 200;

        if (kDebugMode) {
          print('LOGOUT-ALL STATUS: ${res.statusCode}');
          print('LOGOUT-ALL RESPONSE: ${res.body}');
        }
      } catch (e) {
        if (kDebugMode) {
          print('OnlineService logoutAll error: $e');
        }
      }
    }

    await ApiService.clearSession();
    await clearToken();

    return serverRevoked;
  }

  /// One shared HTTP client (Phase 1 / F1): see lib/services/http_pool.dart.
  /// Carries no default headers; Authorization stays per-request.
  static http.Client get _pooled => HttpPool.client;

  static Map<String, String> _headers(String? token) {
    final headers = {
      'Content-Type': 'application/json',
    };

    if (token != null && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }

    return headers;
  }

  // ------------------------------------------------------------
  // AUTHENTICATION - ONE PATH
  // ------------------------------------------------------------
  //
  // register() and login() used to POST to the backend themselves and
  // store ONLY the access token. That produced a half-signed-in state
  // whenever the user authenticated from the settings dialog rather
  // than the login screen:
  //
  //   - ApiService._onlineToken stayed null, so every ApiService call
  //     that gates on it (subscription status, usage, device session)
  //     silently behaved as though signed out;
  //   - the phone refresh token was discarded, so the session could
  //     never be refreshed and died at the first 401.
  //
  // Both now delegate to ApiService, which is the single place that
  // performs the request and persists BOTH tokens. The bool return
  // type is unchanged, so existing callers need no edit.

  /// Registers a user on the Online Backend.
  ///
  /// Returns true when the account was created and the session stored.
  static Future<bool> register(
    String email,
    String username,
    String password,
  ) async {
    final result = await ApiService.register(email, username, password);

    return result != null;
  }

  /// Logs a user in on the Online Backend.
  ///
  /// Returns true when the credentials were accepted and the session
  /// stored.
  static Future<bool> login(
    String email,
    String password,
  ) async {
    final result = await ApiService.login(email, password);

    return result != null && result['token'] != null;
  }

  /// Fetches profile & subscription details from Online Backend
  static Future<Map<String, dynamic>?> fetchProfile() async {
    try {
      var token = await getToken();

      if (token == null) {
        return null;
      }

      var res = await _pooled
          .get(
            Uri.parse('$_onlineBaseUrl/api/v1/auth/me'),
            headers: _headers(token),
          )
          .timeout(_typedTimeout);

      if (res.statusCode == 401) {
        if (kDebugMode) {
          print('OnlineService: Profile token expired. Trying refresh...');
        }

        final refreshed = await ApiService.refreshPhoneAccessToken();

        if (!refreshed) {
          return null;
        }

        token = await getToken();

        if (token == null) {
          return null;
        }

        if (kDebugMode) {
          print('OnlineService: Retrying profile request...');
        }

        res = await _pooled
            .get(
              Uri.parse('$_onlineBaseUrl/api/v1/auth/me'),
              headers: _headers(token),
            )
            .timeout(_typedTimeout);

        // Check for revocation if retry still returns 401 or 403
        if (res.statusCode == 401 || res.statusCode == 403) {
          await ApiService.checkRevocationOnAuthFailure(res.statusCode);
        }
      } else if (res.statusCode == 403) {
        // Check for revocation on 403 without prior 401
        await ApiService.checkRevocationOnAuthFailure(403);
      }

      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
    } catch (e) {
      if (kDebugMode) {
        print('OnlineService fetchProfile error: $e');
      }
    }

    return null;
  }

  /// Fetches registered devices list
  static Future<List<dynamic>> fetchDevices() async {
    try {
      var token = await getToken();

      if (token == null) {
        return [];
      }

      var res = await _pooled
          .get(
            Uri.parse('$_onlineBaseUrl/api/v1/devices'),
            headers: _headers(token),
          )
          .timeout(_typedTimeout);

      if (res.statusCode == 401) {
        if (kDebugMode) {
          print('OnlineService: Devices token expired. Trying refresh...');
        }

        final refreshed = await ApiService.refreshPhoneAccessToken();

        if (!refreshed) {
          return [];
        }

        token = await getToken();

        if (token == null) {
          return [];
        }

        if (kDebugMode) {
          print('OnlineService: Retrying devices request...');
        }

        res = await _pooled
            .get(
              Uri.parse('$_onlineBaseUrl/api/v1/devices'),
              headers: _headers(token),
            )
            .timeout(_typedTimeout);

        // Check for revocation if retry still returns 401 or 403
        if (res.statusCode == 401 || res.statusCode == 403) {
          await ApiService.checkRevocationOnAuthFailure(res.statusCode);
        }
      } else if (res.statusCode == 403) {
        // Check for revocation on 403 without prior 401
        await ApiService.checkRevocationOnAuthFailure(403);
      }

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);

        return data['devices'] as List<dynamic>;
      }
    } catch (e) {
      if (kDebugMode) {
        print('OnlineService fetchDevices error: $e');
      }
    }

    return [];
  }

  /// Revokes a device on the Online Backend.
  ///
  /// Online-side only: the laptop self-heals on its next device-status
  /// check (its sessions are dropped there once the backend reports the
  /// device as no longer active). Uses the phone ACCOUNT token, since
  /// devices live on the Online Backend - never the laptop local token.
  ///
  /// Returns true when the backend accepted the revocation.
  static Future<bool> revokeDevice(String deviceId) async {
    try {
      var token = await getToken();

      if (token == null || deviceId.isEmpty) {
        return false;
      }

      var res = await _pooled
          .delete(
            Uri.parse('$_onlineBaseUrl/api/v1/devices/$deviceId'),
            headers: _headers(token),
          )
          .timeout(_typedTimeout);

      if (res.statusCode == 401) {
        if (kDebugMode) {
          print('OnlineService: Revoke token expired. Trying refresh...');
        }

        final refreshed = await ApiService.refreshPhoneAccessToken();

        if (!refreshed) {
          return false;
        }

        token = await getToken();

        if (token == null) {
          return false;
        }

        if (kDebugMode) {
          print('OnlineService: Retrying revoke request...');
        }

        res = await _pooled
            .delete(
              Uri.parse('$_onlineBaseUrl/api/v1/devices/$deviceId'),
              headers: _headers(token),
            )
            .timeout(_typedTimeout);

        // Check for revocation if retry still returns 401 or 403
        if (res.statusCode == 401 || res.statusCode == 403) {
          await ApiService.checkRevocationOnAuthFailure(res.statusCode);
        }
      } else if (res.statusCode == 403) {
        // Check for revocation on 403 without prior 401
        await ApiService.checkRevocationOnAuthFailure(403);
      }

      return res.statusCode == 200;
    } catch (e) {
      if (kDebugMode) {
        print('OnlineService revokeDevice error: $e');
      }
    }

    return false;
  }

  /// Finds the first registered device that advertises a tunnel URL.
  static Future<String?> fetchLaptopTunnelUrl() async {
    final devices = await fetchDevices();

    if (kDebugMode) {
      print('MY CLOUD DEVICES: $devices');
    }

    if (devices.isEmpty) {
      if (kDebugMode) {
        print('MY CLOUD: No registered devices found.');
      }
      return null;
    }

    for (final device in devices) {
      if (kDebugMode) {
        print('MY CLOUD DEVICE: $device');
      }

      final tunnelUrl = device['tunnel_url'];

      if (tunnelUrl != null && tunnelUrl.toString().isNotEmpty) {
        if (kDebugMode) {
          print('MY CLOUD: Tunnel URL found -> $tunnelUrl');
        }
        return tunnelUrl.toString();
      }
    }

    if (kDebugMode) {
      print('MY CLOUD: No tunnel URL found in devices.');
    }

    return null;
  }

  // ------------------------------------------------------------
  // TYPED VARIANTS (D06, Batch 4b)
  // ------------------------------------------------------------
  //
  // Same requests as fetchDevices(), revokeDevice() and
  // initializePayment(), which stay unchanged for any older caller.
  // These say WHY a call failed, so "no internet" no longer looks
  // like "no laptops", and Buy can show the real refusal.

  static const Duration _typedTimeout = Duration(seconds: 20);

  /// Sends with the account token; on a 401, refreshes once and
  /// retries. Returns null when there is no saved account token.
  static Future<http.Response?> _sendWithRefresh(
    Future<http.Response> Function(String token) send,
  ) async {
    var token = await getToken();
    if (token == null) return null;

    var res = await send(token).timeout(_typedTimeout);

    if (res.statusCode == 401) {
      final refreshed = await ApiService.refreshPhoneAccessToken();
      if (!refreshed) return res;

      token = await getToken();
      if (token == null) return res;

      res = await send(token).timeout(_typedTimeout);

      // Check for revocation if retry still returns 401 or 403
      if (res.statusCode == 401 || res.statusCode == 403) {
        await ApiService.checkRevocationOnAuthFailure(res.statusCode);
      }
    } else if (res.statusCode == 403) {
      // Check for revocation on 403 without prior 401
      await ApiService.checkRevocationOnAuthFailure(403);
    }

    return res;
  }

  static ApiResult<T> _signedOut<T>() {
    return ApiResult<T>.error(
      FailureKind.unauthorized,
      'You are not signed in. Please sign in again.',
      scope: ApiScope.online,
    );
  }

  /// Reads a coded error body: {"detail": {"code": ..., "message": ...}}.
  /// Returns nulls when the body is not in that shape.
  static Map<String, String?> _codedDetail(String body) {
    String? code;
    String? message;

    try {
      final decoded = jsonDecode(body);
      final detail = decoded is Map ? decoded['detail'] : null;

      if (detail is Map) {
        final c = detail['code'];
        final m = detail['message'];

        if (c is String) code = c;
        if (m is String) message = m;
      }
    } catch (_) {
      // Not JSON.
    }

    return {'code': code, 'message': message};
  }

  static ApiFailure _onlineFailure(
    http.Response res, {
    String fallback = 'Something went wrong. Please try again.',
  }) {
    final status = res.statusCode;

    if (status == 429) {
      return ApiFailure(
        kind: FailureKind.unavailable,
        message: ApiService.onlineRateLimitMessage(res.body),
        scope: ApiScope.online,
        statusCode: status,
        code: 'rate_limited',
      );
    }

    final String message;

    if (status == 401) {
      message = 'Your session expired. Please sign in again.';
    } else if (status >= 500) {
      message = _safeDetail(
        res.body,
        fallback: 'j-Cloud online is having trouble. Try again shortly.',
      );
    } else {
      message = _safeDetail(res.body, fallback: fallback);
    }

    return ApiFailure(
      kind: failureKindForStatus(status),
      message: message,
      scope: ApiScope.online,
      statusCode: status,
      code: _codedDetail(res.body)['code'],
    );
  }

  static ApiFailure _errorFailure(Object e) {
    final FailureKind kind;

    if (e is SocketException || e is TimeoutException || e is HttpException) {
      kind = FailureKind.unreachable;
    } else if (e is FormatException) {
      kind = FailureKind.malformedResponse;
    } else {
      kind = FailureKind.unknown;
    }

    return ApiFailure(
      kind: kind,
      message: defaultMessageFor(kind, scope: ApiScope.online),
      scope: ApiScope.online,
      cause: e,
    );
  }

  /// Typed device list. A failure is never an empty list.
  static Future<ApiResult<List<dynamic>>> fetchDevicesResult() async {
    try {
      final res = await _sendWithRefresh(
        (token) => _pooled.get(
          Uri.parse('$_onlineBaseUrl/api/v1/devices'),
          headers: _headers(token),
        ),
      );

      if (res == null) return _signedOut<List<dynamic>>();

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);

        if (data is Map && data['devices'] is List) {
          return ApiResult<List<dynamic>>.success(
            data['devices'] as List<dynamic>,
          );
        }

        return ApiResult<List<dynamic>>.error(
          FailureKind.malformedResponse,
          defaultMessageFor(
            FailureKind.malformedResponse,
            scope: ApiScope.online,
          ),
          scope: ApiScope.online,
          statusCode: res.statusCode,
        );
      }

      AppLog.w('OnlineService', 'Devices request failed: ${res.statusCode}');
      return ApiResult<List<dynamic>>.failure(
        _onlineFailure(
          res,
          fallback: 'Could not load your devices. Please try again.',
        ),
      );
    } catch (e) {
      AppLog.w('OnlineService', 'Devices request error: $e');
      return ApiResult<List<dynamic>>.failure(_errorFailure(e));
    }
  }

  /// Stage B0: hosted credentials check, using the existing account refresh path.
  /// This does not register a phone or send a notification.
  static Future<ApiResult<Map<String, dynamic>>>
      fetchNotificationSenderStatusResult() async {
    try {
      final res = await _sendWithRefresh(
        (token) => _pooled.get(
          Uri.parse('$_onlineBaseUrl/api/v1/notifications/sender-status'),
          headers: _headers(token),
        ),
      );
      if (res == null) {
        return _signedOut<Map<String, dynamic>>();
      }
      if (res.statusCode != 200) {
        return ApiResult<Map<String, dynamic>>.failure(
          _onlineFailure(res,
              fallback: 'Could not check the online notification sender.'),
        );
      }
      final data = jsonDecode(res.body);
      if (data is! Map<String, dynamic>) {
        return ApiResult<Map<String, dynamic>>.error(
          FailureKind.malformedResponse,
          defaultMessageFor(FailureKind.malformedResponse,
              scope: ApiScope.online),
          scope: ApiScope.online,
        );
      }
      return ApiResult<Map<String, dynamic>>.success(data);
    } catch (e) {
      return ApiResult<Map<String, dynamic>>.failure(_errorFailure(e));
    }
  }

  /// Typed profile (D06 remainder). Same request as fetchProfile(),
  /// which stays unchanged for any older caller. A failure says why:
  /// signed out, no internet, or a server problem.
  static Future<ApiResult<Map<String, dynamic>>> fetchProfileResult() async {
    try {
      final res = await _sendWithRefresh(
        (token) => _pooled.get(
          Uri.parse('$_onlineBaseUrl/api/v1/auth/me'),
          headers: _headers(token),
        ),
      );

      if (res == null) return _signedOut<Map<String, dynamic>>();

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);

        if (data is Map) {
          return ApiResult<Map<String, dynamic>>.success(
            Map<String, dynamic>.from(data),
          );
        }

        return ApiResult<Map<String, dynamic>>.error(
          FailureKind.malformedResponse,
          defaultMessageFor(
            FailureKind.malformedResponse,
            scope: ApiScope.online,
          ),
          scope: ApiScope.online,
          statusCode: res.statusCode,
        );
      }

      AppLog.w('OnlineService', 'Profile request failed: ${res.statusCode}');
      return ApiResult<Map<String, dynamic>>.failure(
        _onlineFailure(
          res,
          fallback: 'Could not load your account. Please try again.',
        ),
      );
    } catch (e) {
      AppLog.w('OnlineService', 'Profile request error: $e');
      return ApiResult<Map<String, dynamic>>.failure(_errorFailure(e));
    }
  }

  /// Typed revoke. Success carries true.
  static Future<ApiResult<bool>> revokeDeviceResult(String deviceId) async {
    if (deviceId.isEmpty) {
      return ApiResult<bool>.error(
        FailureKind.unknown,
        'This device could not be identified.',
        scope: ApiScope.online,
      );
    }

    try {
      final res = await _sendWithRefresh(
        (token) => _pooled.delete(
          Uri.parse('$_onlineBaseUrl/api/v1/devices/$deviceId'),
          headers: _headers(token),
        ),
      );

      if (res == null) return _signedOut<bool>();

      if (res.statusCode == 200) {
        return ApiResult<bool>.success(true);
      }

      AppLog.w('OnlineService', 'Revoke request failed: ${res.statusCode}');

      if (res.statusCode == 404) {
        return ApiResult<bool>.error(
          FailureKind.notFound,
          'That device is no longer on your account.',
          scope: ApiScope.online,
          statusCode: 404,
        );
      }

      return ApiResult<bool>.failure(
        _onlineFailure(
          res,
          fallback: 'Could not revoke the device. Please try again.',
        ),
      );
    } catch (e) {
      AppLog.w('OnlineService', 'Revoke request error: $e');
      return ApiResult<bool>.failure(_errorFailure(e));
    }
  }

  /// What a batch revocation actually did.
  ///
  /// The backend answers the whole call atomically: every named device,
  /// its refresh tokens and its relay sessions are revoked in ONE
  /// transaction, or none are. A device that was already revoked is a
  /// no-op rather than an error and is reported separately, so
  /// "already done" can be told apart from "revoked now".
  ///
  /// A failed call returns NO result object at all: the UI must read
  /// the ApiResult failure and refresh the list, never assume a partial
  /// revocation.
  static const int _revokeBatchMaxDevices = 100;

  /// Typed batch revoke of several of the CALLER'S OWN devices
  /// (`POST /api/v1/devices/revoke-batch`).
  ///
  /// Safety rules, mirroring the single-device path:
  ///  - blank ids are dropped and duplicates collapsed, so the request
  ///    body can never carry an empty device id;
  ///  - the selection is capped at the backend's own cap (100), so a
  ///    huge selection is refused HERE instead of being answered with
  ///    a validation error the UI would have to translate;
  ///  - the 200 body must contain the documented `revoked` /
  ///    `already_revoked` string lists; anything else is a malformed
  ///    response, never a silent success;
  ///  - 404 means the backend found a device that is not the caller's
  ///    and refused the WHOLE call, so nothing was revoked.
  static Future<ApiResult<DeviceRevokeBatchResult>>
  revokeDevicesBatchResult(List<String> deviceIds) async {
    final ids = <String>{};
    for (final id in deviceIds) {
      final trimmed = id.trim();
      if (trimmed.isNotEmpty) ids.add(trimmed);
    }

    if (ids.isEmpty) {
      return ApiResult<DeviceRevokeBatchResult>.error(
        FailureKind.unknown,
        'No devices were selected.',
        scope: ApiScope.online,
      );
    }

    if (ids.length > _revokeBatchMaxDevices) {
      return ApiResult<DeviceRevokeBatchResult>.error(
        FailureKind.unknown,
        'Too many devices at once. Revoke them in smaller groups.',
        scope: ApiScope.online,
      );
    }

    try {
      final res = await _sendWithRefresh(
        (token) => _pooled.post(
          Uri.parse('$_onlineBaseUrl/api/v1/devices/revoke-batch'),
          headers: _headers(token),
          body: jsonEncode({'device_ids': ids.toList()}),
        ),
      );

      if (res == null) return _signedOut<DeviceRevokeBatchResult>();

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);

        if (data is Map) {
          final revoked = _stringList(data['revoked']);
          final alreadyRevoked = _stringList(data['already_revoked']);

          if (revoked != null && alreadyRevoked != null) {
            return ApiResult<DeviceRevokeBatchResult>.success(
              DeviceRevokeBatchResult(
                revoked: revoked,
                alreadyRevoked: alreadyRevoked,
              ),
            );
          }
        }

        AppLog.w('OnlineService', 'Batch revoke response incomplete');
        return ApiResult<DeviceRevokeBatchResult>.error(
          FailureKind.malformedResponse,
          defaultMessageFor(
            FailureKind.malformedResponse,
            scope: ApiScope.online,
          ),
          scope: ApiScope.online,
          statusCode: res.statusCode,
        );
      }

      AppLog.w('OnlineService', 'Batch revoke failed: ${res.statusCode}');

      if (res.statusCode == 404) {
        return ApiResult<DeviceRevokeBatchResult>.error(
          FailureKind.notFound,
          'One of those devices is no longer on your account. '
          'Nothing was revoked.',
          scope: ApiScope.online,
          statusCode: 404,
        );
      }

      return ApiResult<DeviceRevokeBatchResult>.failure(
        _onlineFailure(
          res,
          fallback: 'Could not revoke the selected devices. Please try again.',
        ),
      );
    } catch (e) {
      AppLog.w('OnlineService', 'Batch revoke error: $e');
      return ApiResult<DeviceRevokeBatchResult>.failure(_errorFailure(e));
    }
  }

  /// A list of strings, or null when the value is not that shape.
  static List<String>? _stringList(Object? value) {
    if (value is! List) return null;
    return value.whereType<String>().toList();
  }

  /// Checks for account deletion or device revocation events.
  ///
  /// Calls the backend's revocation-check endpoint which returns any
  /// revocation events (device_revoked or account_deleted) for the
  /// Typed payment start. Sends only the plan name, like
  /// initializePayment(); the backend decides the price.
  static Future<ApiResult<PaymentInitResult>> initializePaymentResult(
    String planName,
  ) async {
    try {
      final res = await _sendWithRefresh(
        (token) => _pooled.post(
          Uri.parse('$_onlineBaseUrl/api/v1/subscriptions/initialize'),
          headers: _headers(token),
          body: jsonEncode({
            'plan_name': planName,
          }),
        ),
      );

      if (res == null) return _signedOut<PaymentInitResult>();

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final authorizationUrl =
            data is Map ? data['authorization_url']?.toString() : null;
        final reference = data is Map ? data['reference']?.toString() : null;

        if (authorizationUrl == null ||
            authorizationUrl.isEmpty ||
            reference == null ||
            reference.isEmpty) {
          AppLog.w('OnlineService', 'Payment start response incomplete');
          return ApiResult<PaymentInitResult>.error(
            FailureKind.malformedResponse,
            'The payment page could not be opened. Please try again.',
            scope: ApiScope.online,
            statusCode: res.statusCode,
          );
        }

        return ApiResult<PaymentInitResult>.success(
          PaymentInitResult(
            authorizationUrl: authorizationUrl,
            reference: reference,
            planName: planName,
          ),
        );
      }

      AppLog.w('OnlineService', 'Payment start failed: ${res.statusCode}');
      return ApiResult<PaymentInitResult>.failure(
        _onlineFailure(
          res,
          fallback: 'Could not start the payment. Please try again.',
        ),
      );
    } catch (e) {
      AppLog.w('OnlineService', 'Payment start error: $e');
      return ApiResult<PaymentInitResult>.failure(_errorFailure(e));
    }
  }

  /// Initializes a Paystack transaction.
  ///
  /// The Flutter app sends ONLY the plan name.
  /// The Online Backend decides the actual price.
  ///
  /// Returns a [PaymentInitResult] carrying the authorization URL and
  /// the Paystack `reference`, or null when initialization failed.
  /// The reference is REQUIRED to verify the payment afterwards.
  static Future<PaymentInitResult?> initializePayment(
    String planName,
  ) async {
    try {
      var token = await getToken();

      if (token == null) {
        if (kDebugMode) {
          print('PAYMENT ERROR: OnlineService has NO JWT token');
        }
        return null;
      }

      if (kDebugMode) {
        print('PAYMENT: OnlineService has JWT token');
        print('PAYMENT PLAN: $planName');
      }

      var res = await _pooled
          .post(
            Uri.parse(
              '$_onlineBaseUrl/api/v1/subscriptions/initialize',
            ),
            headers: _headers(token),
            body: jsonEncode({
              'plan_name': planName,
            }),
          )
          .timeout(_typedTimeout);

      if (res.statusCode == 401) {
        if (kDebugMode) {
          print(
            'OnlineService: Payment token expired. Trying refresh...',
          );
        }

        final refreshed = await ApiService.refreshPhoneAccessToken();

        if (!refreshed) {
          return null;
        }

        token = await getToken();

        if (token == null) {
          return null;
        }

        if (kDebugMode) {
          print(
            'OnlineService: Retrying payment initialization...',
          );
        }

        res = await _pooled
            .post(
              Uri.parse(
                '$_onlineBaseUrl/api/v1/subscriptions/initialize',
              ),
              headers: _headers(token),
              body: jsonEncode({
                'plan_name': planName,
              }),
            )
            .timeout(_typedTimeout);

        // Check for revocation if retry still returns 401 or 403
        if (res.statusCode == 401 || res.statusCode == 403) {
          await ApiService.checkRevocationOnAuthFailure(res.statusCode);
        }
      } else if (res.statusCode == 403) {
        // Check for revocation on 403 without prior 401
        await ApiService.checkRevocationOnAuthFailure(403);
      }

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);

        final authorizationUrl = data['authorization_url'] as String?;
        final reference = data['reference'] as String?;

        if (authorizationUrl == null ||
            authorizationUrl.isEmpty ||
            reference == null ||
            reference.isEmpty) {
          if (kDebugMode) {
            print(
              'OnlineService initializePayment: response missing '
              'authorization_url or reference.',
            );
          }
          return null;
        }

        return PaymentInitResult(
          authorizationUrl: authorizationUrl,
          reference: reference,
          planName: planName,
        );
      }

      if (kDebugMode) {
        print(
          'OnlineService initializePayment failed: '
          '${res.statusCode} ${res.body}',
        );
      }
    } catch (e) {
      if (kDebugMode) {
        print(
          'OnlineService initializePayment error: $e',
        );
      }
    }

    return null;
  }

  /// Asks the Online Backend to verify a Paystack payment.
  ///
  /// The backend queries Paystack directly, validates status, currency,
  /// plan and amount, proves ownership by matching the Paystack
  /// customer email to the signed-in account, then applies entitlement.
  /// The client supplies ONLY the reference - never amount, plan,
  /// currency, email or user id.
  ///
  /// Returns a [PaymentVerifyResult]. Never throws for network errors;
  /// those come back as [PaymentVerifyResult.unreachable].
  static Future<PaymentVerifyResult> verifyPayment(
    String reference,
  ) async {
    final trimmed = reference.trim();

    if (trimmed.isEmpty) {
      return PaymentVerifyResult.invalidReference();
    }

    try {
      var token = await getToken();

      if (token == null) {
        return PaymentVerifyResult.notAuthenticated();
      }

      var res = await _pooled
          .post(
            Uri.parse(
              '$_onlineBaseUrl/api/v1/subscriptions/verify',
            ),
            headers: _headers(token),
            body: jsonEncode({
              'reference': trimmed,
            }),
          )
          .timeout(_typedTimeout);

      if (res.statusCode == 401) {
        if (kDebugMode) {
          print(
            'OnlineService: Verify token expired. Trying refresh...',
          );
        }

        final refreshed = await ApiService.refreshPhoneAccessToken();

        if (!refreshed) {
          return PaymentVerifyResult.notAuthenticated();
        }

        token = await getToken();

        if (token == null) {
          return PaymentVerifyResult.notAuthenticated();
        }

        if (kDebugMode) {
          print(
            'OnlineService: Retrying payment verification...',
          );
        }

        res = await _pooled
            .post(
              Uri.parse(
                '$_onlineBaseUrl/api/v1/subscriptions/verify',
              ),
              headers: _headers(token),
              body: jsonEncode({
                'reference': trimmed,
              }),
            )
            .timeout(_typedTimeout);

        // Check for revocation if retry still returns 401 or 403
        if (res.statusCode == 401 || res.statusCode == 403) {
          await ApiService.checkRevocationOnAuthFailure(res.statusCode);
        }
      } else if (res.statusCode == 403) {
        // Check for revocation on 403 without prior 401
        await ApiService.checkRevocationOnAuthFailure(403);
      }

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);

        if (data is Map<String, dynamic> && data['status'] == 'success') {
          return PaymentVerifyResult.success(
            plan: (data['plan'] ?? '').toString(),
            subscriptionStatus: (data['subscription_status'] ?? '').toString(),
          );
        }

        // 200 but not the success shape - treat as unconfirmed.
        return PaymentVerifyResult.failed();
      }

      if (res.statusCode == 403) {
        final coded = _codedDetail(res.body);

        // A confirmed payment withheld only because the account is
        // unverified: preserved by the backend, not a failure.
        if (coded['code'] == 'email_verification_required') {
          return PaymentVerifyResult.requiresEmailVerification(
            message: coded['message'],
          );
        }

        return PaymentVerifyResult.notAuthenticated(
          message: _safeDetail(
            res.body,
            fallback: 'That payment does not belong to your account.',
          ),
        );
      }

      if (res.statusCode == 400) {
        final detail = _safeDetail(
          res.body,
          fallback: 'We could not confirm that payment. If you were '
              'charged, it will appear shortly.',
        );

        // A missing/blank reference is surfaced distinctly from a
        // payment that simply is not confirmed yet.
        if (trimmed.isEmpty) {
          return PaymentVerifyResult.invalidReference(
            message: detail,
          );
        }

        return PaymentVerifyResult.failed(message: detail);
      }

      if (kDebugMode) {
        print(
          'OnlineService verifyPayment failed: '
          '${res.statusCode} ${res.body}',
        );
      }

      return PaymentVerifyResult.failed(
        message: _safeDetail(res.body),
      );
    } catch (e) {
      if (kDebugMode) {
        print('OnlineService verifyPayment error: $e');
      }

      return PaymentVerifyResult.unreachable();
    }
  }

  /// Activates the account's seven-day Premium trial.
  ///
  /// The client sends NOTHING: eligibility, email verification and the
  /// trial window are all decided by the backend, which is the only
  /// authority on whether a trial exists. A coded 403
  /// (`email_verification_required`) means the user must verify first; a
  /// 409 means the trial was already used.
  static Future<ApiResult<Map<String, dynamic>>> activateTrial() async {
    try {
      final res = await _sendWithRefresh(
        (token) => _pooled.post(
          Uri.parse('$_onlineBaseUrl/api/v1/subscriptions/trial/activate'),
          headers: _headers(token),
          body: jsonEncode(const <String, dynamic>{}),
        ),
      );

      if (res == null) return _signedOut<Map<String, dynamic>>();

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);

        if (data is Map<String, dynamic> && data['status'] == 'success') {
          return ApiResult<Map<String, dynamic>>.success(data);
        }

        return ApiResult<Map<String, dynamic>>.failure(
          const ApiFailure(
            kind: FailureKind.malformedResponse,
            message: 'The trial could not be started. Please try again.',
            scope: ApiScope.online,
            statusCode: 200,
          ),
        );
      }

      AppLog.w('OnlineService', 'Trial activation failed: ${res.statusCode}');

      return ApiResult<Map<String, dynamic>>.failure(
        _onlineFailure(
          res,
          fallback: 'Could not activate the free trial. Please try again.',
        ),
      );
    } catch (e) {
      AppLog.w('OnlineService', 'Trial activation error: $e');
      return ApiResult<Map<String, dynamic>>.failure(_errorFailure(e));
    }
  }

  /// Reconciles a payment the backend preserved while the account was
  /// unverified, after the account has verified its email.
  ///
  /// The backend re-queries Paystack, revalidates reference/amount/
  /// currency/plan/customer email, requires the CURRENT database
  /// verification state, and applies through the one idempotent
  /// entitlement path. The client supplies only its own reference.
  static Future<PaymentVerifyResult> reconcilePayment(
    String reference,
  ) async {
    final trimmed = reference.trim();

    if (trimmed.isEmpty) {
      return PaymentVerifyResult.invalidReference();
    }

    try {
      final res = await _sendWithRefresh(
        (token) => _pooled.post(
          Uri.parse('$_onlineBaseUrl/api/v1/subscriptions/reconcile'),
          headers: _headers(token),
          body: jsonEncode({
            'reference': trimmed,
          }),
        ),
      );

      if (res == null) return PaymentVerifyResult.notAuthenticated();

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);

        if (data is Map<String, dynamic> && data['status'] == 'success') {
          return PaymentVerifyResult.reconciled(
            plan: (data['plan'] ?? '').toString(),
            subscriptionStatus: (data['subscription_status'] ?? '').toString(),
            applied: data['applied'] == true,
          );
        }

        return PaymentVerifyResult.failed();
      }

      if (res.statusCode == 403) {
        final coded = _codedDetail(res.body);

        if (coded['code'] == 'email_verification_required') {
          return PaymentVerifyResult.requiresEmailVerification(
            message: coded['message'],
          );
        }

        return PaymentVerifyResult.notAuthenticated(
          message: _safeDetail(
            res.body,
            fallback: 'That payment does not belong to your account.',
          ),
        );
      }

      if (res.statusCode == 503) {
        return PaymentVerifyResult.unreachable(
          message: _safeDetail(
            res.body,
            fallback: 'Payment check is temporarily unavailable. '
                'Your payment is safe - try again in a moment.',
          ),
        );
      }

      AppLog.w('OnlineService', 'Reconcile failed: ${res.statusCode}');

      return PaymentVerifyResult.failed(
        message: _safeDetail(res.body),
      );
    } catch (e) {
      AppLog.w('OnlineService', 'Reconcile error: $e');
      return PaymentVerifyResult.unreachable();
    }
  }

  /// Deletes the authenticated account and all associated data.
  ///
  /// Returns true when the account was deleted and local credentials
  /// were cleared. Returns false without touching local credentials
  /// when the request fails.
  static Future<bool> deleteAccount() async {
    try {
      var token = await getToken();

      if (token == null || token.isEmpty) {
        return false;
      }

      final res = await _pooled
          .delete(
            Uri.parse('$_onlineBaseUrl/api/v1/account'),
            headers: _headers(token),
          )
          .timeout(_typedTimeout);

      if (res.statusCode == 401) {
        if (kDebugMode) {
          print(
              'OnlineService: delete account token expired. Trying refresh...');
        }

        final refreshed = await ApiService.refreshPhoneAccessToken();

        if (!refreshed) {
          return false;
        }

        token = await getToken();

        if (token == null || token.isEmpty) {
          return false;
        }

        if (kDebugMode) {
          print('OnlineService: Retrying delete account request...');
        }

        final res2 = await _pooled
            .delete(
              Uri.parse('$_onlineBaseUrl/api/v1/account'),
              headers: _headers(token),
            )
            .timeout(_typedTimeout);

        if (res2.statusCode == 200) {
          await _clearDeletedAccountSession();
          return true;
        }

        return false;
      }

      if (kDebugMode) {
        print('OnlineService deleteAccount status: ${res.statusCode}');
        print('OnlineService deleteAccount response: ${res.body}');
      }

      if (res.statusCode == 200) {
        await _clearDeletedAccountSession();
        return true;
      }
    } catch (e) {
      if (kDebugMode) {
        print('OnlineService deleteAccount error: $e');
      }
    }

    return false;
  }

  /// Clears every local credential for an account that no longer exists.
  ///
  /// The access token may still be valid for up to an hour, and the
  /// refresh token is stored server-side on a row that has been
  /// deleted, so both must be dropped locally as soon as deletion is
  /// confirmed - regardless of whether it succeeded on the first
  /// attempt or only after a token refresh.
  static Future<void> _clearDeletedAccountSession() async {
    // Delegate to ApiService so a deleted account drops the laptop
    // session and saved address too, not just the phone credentials.
    await ApiService.handleDeletedAccount();
    await clearToken();
  }
}
