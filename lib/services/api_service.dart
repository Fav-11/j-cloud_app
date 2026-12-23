// lib/services/api_service.dart
import 'dart:convert';
import 'dart:io';
import 'dart:async';
import '../models/api_result.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/app_file.dart';
import '../models/recovery_models.dart';
import '../models/system_info.dart';
import '../utils/app_log.dart';
import 'connectivity_service.dart';
import 'laptop_trust.dart';
import 'http_pool.dart';
import 'pairing_recovery.dart';
import 'phone_device_identity.dart';
import 'reset_phone_proof.dart';
import 'paired_laptop_device_id.dart';
import 'relay_e2e.dart';
import 'relay_service.dart';

/// Result of asking the laptop to reactivate itself.
class LaptopReactivateResult {
  final bool success;
  final String message;

  const LaptopReactivateResult({
    required this.success,
    required this.message,
  });
}

/// One page of a directory listing, with paging metadata.
///
/// The laptop returns total = the FULL number of entries in the
/// directory, independent of the slice, so the UI can show
/// "showing X of Y" and know when to stop loading more.
class PagedFiles {
  final List<AppFile> items;
  final int total;
  final int offset;
  final int? limit;

  /// True only when the laptop actually returned a `total`.
  ///
  /// server.py's browse_files returns {current_path, items} and nothing
  /// else: no total, no limit, no offset. It also ignores the limit and
  /// offset query parameters this client sends. So when this flag is
  /// false the app has received the WHOLE directory in one response and
  /// has no basis for claiming "showing 50 of 900" or offering a
  /// "Load more" button. Recording that explicitly is what stops the UI
  /// inventing paging that does not exist. See D02 / F3.
  final bool serverPaginated;

  const PagedFiles({
    required this.items,
    required this.total,
    required this.offset,
    this.limit,
    this.serverPaginated = false,
  });

  /// True when more entries remain beyond this page.
  ///
  /// Always false when the server did not paginate, because in that
  /// case there is no "beyond this page".
  bool get hasMore => serverPaginated && offset + items.length < total;

  static const PagedFiles empty = PagedFiles(
    items: <AppFile>[],
    total: 0,
    offset: 0,
  );
}

/// Result of a single-item file operation (rename, delete, create folder).
///
/// Carries the real reason a call failed - HTTP status plus the safe
/// user-facing message the server returned - instead of collapsing every
/// failure into a bare `false`.
///
/// Added alongside the existing bool-returning methods (which are
/// unchanged); callers opt in by using the *Typed variants.
class FileOpResult {
  final bool success;

  /// HTTP status code when a response was received, else null (network
  /// failure or an exception before a response).
  final int? statusCode;

  /// Safe, user-facing message. On failure this is the server's `detail`
  /// when it sent one, otherwise the same generic fallback the screens
  /// already show.
  final String message;

  const FileOpResult({
    required this.success,
    required this.statusCode,
    required this.message,
  });
}

/// Result of a password-reset request.
///
/// Same reason as UploadResult: the auth screens want a typed answer,
/// and when the online backend grows a reset endpoint only
/// ApiService.requestPasswordResetResult changes — the screens stay put.
class PasswordResetResult {
  final bool success;

  /// A message safe to show the user.
  final String message;

  /// Why the request failed, when it did.
  final FailureKind? failureKind;

  /// The one-time code the server echoed back, when this phone proved
  /// the account's live session (STAGE6 Option A′) and the server
  /// therefore delivered it here instead of by email. Null means the
  /// email is the only place it exists, so the caller must ask for it.
  final String? resetCode;

  const PasswordResetResult({
    required this.success,
    required this.message,
    this.failureKind,
    this.resetCode,
  });
}

/// Result of an upload.
///
/// Same shape as FileOpResult; kept as its own type so upload call sites
/// can evolve independently (e.g. if the server later returns the stored
/// file's metadata) without affecting the other file operations.
class UploadResult {
  final bool success;
  final int? statusCode;
  final String message;

  /// S6. Set only on success when the laptop sent a note beyond the
  /// normal success text (e.g. the daily limit is now reached).
  final String? notice;

  const UploadResult({
    required this.success,
    required this.statusCode,
    required this.message,
    this.notice,
  });
}

// ---------------------------------------------------------------
// MANUAL CONNECTION SELECTION TYPES (F10)
// ---------------------------------------------------------------
//
// These are top-level types because Dart does not allow enums or
// classes to be declared inside another class.

enum ConnectionMethod {
  lan,
  relay,
  quickTunnel,
}

/// Per-method connection state used by the UI tiles.
class ManualConnectionState {
  final ConnectionMethod method;
  final ManualConnectionStatus status;
  final String? detail; // e.g. latency "42ms" when connected, or error text

  const ManualConnectionState({
    required this.method,
    required this.status,
    this.detail,
  });

  /// True when this method is the currently active connection.
  bool get isActive =>
      ApiService.isConnected && ApiService._connectionMode == _modeFor(method);

  static String _modeFor(ConnectionMethod m) {
    switch (m) {
      case ConnectionMethod.lan:
        return 'local';
      case ConnectionMethod.relay:
      case ConnectionMethod.quickTunnel:
        return 'remote';
    }
  }
}

enum ManualConnectionStatus {
  available, // not yet tried / ready to try
  connecting, // attempt in flight
  connected, // this method is the active connection
  unavailable, // method cannot be used (e.g. Premium missing for relay)
  failed, // attempt failed; see failure message
}

// ============================================================
// LOCAL SESSION RENEWAL — top-level types
// ============================================================
//
// These are top-level (not nested in ApiService) because Dart does not
// allow member classes inside a class.
//
// RenewalFailureKind classifies why a local-session renewal could not
// complete:
//   temporary  → network / 503 / 429 / 5xx; preserve the local token,
//                do not delete secure storage, do not fire onUnauthorized.
//   permanent  → 401 after phone refresh, 403 revocation, 404 wrong
//                account / no device identity; clear credentials per the
//                existing security rules.
//
// LocalRenewalResult is the typed result of a renewal attempt: it preserves
// the HTTP status code, any stable server error code, and the failure
// category so callers can decide whether to clear credentials or report a
// temporary problem.
//
// ============================================================

/// Classifies why a local-session renewal could not complete.
enum RenewalFailureKind {
  /// The failure is transient; credentials must be preserved.
  temporary,

  /// The failure establishes that the local session cannot be trusted or
  /// renewed; credentials are cleared.
  permanent,
}

/// Typed result of a local-session renewal attempt.
///
/// Preserves the HTTP status code, any stable error code from the server,
/// and the failure category so callers can decide whether to clear
/// credentials or simply report a temporary problem.
class LocalRenewalResult {
  const LocalRenewalResult({
    required this.success,
    this.statusCode,
    this.code,
    this.kind = RenewalFailureKind.permanent,
  });

  final bool success;
  final int? statusCode;
  final String? code;
  final RenewalFailureKind kind;
}

class ApiService {
  static String _baseUrl = 'http://127.0.0.1:8000';

  // ------------------------------------------------------------
  // TUNNEL E2E (Cloudflare Quick Tunnel)
  // ------------------------------------------------------------
  //
  // Cloudflare terminates TLS on the Quick Tunnel, so request and
  // response bodies are encrypted with the relay's existing wire
  // format (RelayE2e: u8 version | 12B nonce | ct+tag).
  //
  // The key is minted by the online backend and read from the
  // ONLINE device list, over the account-authenticated channel.
  // It is never fetched from the laptop: that answer travels through
  // the tunnel the key protects.
  //
  // Scope is JSON endpoints only. Upload, download and preview stream
  // file bytes; whole-body AES-GCM would buffer whole files.
  static Uint8List? _tunnelE2EKey;
  static int _tunnelE2EEpoch = 0;
  static String? _tunnelE2eHost;

  // One GCM cipher per tunnel key, reused across requests. A fresh
  // cipher+engine for every control request was the same class of cost the
  // relay mux removed; the bodies here are small, but a folder page is not.
  static RelayE2eCipher? _tunnelCipher;
  static Uint8List? _tunnelCipherKey;

  static const List<String> _tunnelE2ePrefixes = <String>[
    '/api/v1/files/browse',
    '/api/v1/files/rename',
    '/api/v1/files/delete',
    '/api/v1/files/copy',
    '/api/v1/files/move',
    '/api/v1/folders/allow',
    '/api/v1/folders/allowed',
    '/api/v1/storage',
    '/api/v1/exports',
    '/api/v1/system/info',
    '/api/v1/system/restart',
  ];

  static bool _isTunnelE2ePath(String path) =>
      _tunnelE2ePrefixes.any(path.startsWith);

  /// The reusable tunnel cipher for [key], created once per key. Wire
  /// format is unchanged; only the allocation is removed.
  static RelayE2eCipher _tunnelCipherFor(Uint8List key) {
    final cached = _tunnelCipher;
    final cachedKey = _tunnelCipherKey;

    if (cached != null &&
        cachedKey != null &&
        cachedKey.length == key.length &&
        _sameBytes(cachedKey, key)) {
      return cached;
    }

    final cipher = RelayE2eCipher.forKey(key);

    _tunnelCipher = cipher;
    _tunnelCipherKey = Uint8List.fromList(key);

    return cipher;
  }

  static bool _sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;

    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }

    return true;
  }

  /// Test seam: point _baseUrl at a local test server.
  @visibleForTesting
  static void setBaseUrlForTesting(String? base) {
    _baseUrl = base ?? 'http://127.0.0.1:8000';
  }

  /// Test seam: replace the network resolution step so a resume retry
  /// does not attempt real discovery/relay setup.
  @visibleForTesting
  static Future<bool> Function()? resolveActiveUrlForTesting;

  /// Test seam: install a tunnel key without an online round trip.
  @visibleForTesting
  static void setTunnelE2eKeyForTesting(String? base64Key, {int epoch = 1}) {
    _tunnelE2EKey = RelayE2e.decodeKey(base64Key);
    _tunnelE2EEpoch = epoch;
    _tunnelE2eHost = null;
  }

  /// Test seam: bind the E2E layer to a host (normally the tunnel URL).
  @visibleForTesting
  static void setTunnelE2eHostForTesting(String? host) {
    _tunnelE2eHost = host;
  }

  /// Test seam: wrap a client in the tunnel E2E layer.
  @visibleForTesting
  static http.Client tunnelE2eClientForTesting(http.Client inner) =>
      _TunnelE2eClient(inner);

  // Two separate tokens:
  // Online token = accounts, registration, login, billing, devices
  // Local token = laptop file server access
  static String? _onlineToken;
  static String? _phoneRefreshToken;
  static String? _localToken;

  // Renewal concurrency guards are declared next to their
  // implementations below; the testing seams here reference them.

  // ------------------------------------------------------------
  // TESTING SEAMS
  // ------------------------------------------------------------
  /// TESTING SEAM: read the current local token value for tests.
  static String? get localTokenForTesting => _localToken;

  /// TESTING SEAM: read the current online token value for tests.
  static String? get onlineTokenForTesting => _onlineToken;

  /// TESTING SEAM: read the current phone refresh token value for tests.
  static String? get phoneRefreshTokenForTesting => _phoneRefreshToken;

  /// TESTING SEAM: read the /system/pair submit timeout so a test can hold
  /// the budget against the laptop's measured worst case.
  static Duration get pairingSubmitTimeoutForTesting => _pairingSubmitTimeout;

  /// TESTING SEAM: set auth state for tests without making HTTP calls.
  static void setAuthStateForTesting({
    String? onlineToken,
    String? phoneRefreshToken,
    String? localToken,
    String? accountId,
  }) {
    _onlineToken = onlineToken;
    _phoneRefreshToken = phoneRefreshToken;
    _localToken = localToken;
    _cachedAccountId = accountId;
  }

  /// TESTING SEAM: reset renewal in-flight guards so each test starts clean.
  static void resetRenewalStateForTesting() {
    _localRenewalInFlight = null;
    _phoneRefreshInFlight = null;
    _lastRefreshUnreachable = false;
    _lastLocalRenewalFailureKind = null;
  }

  /// TESTING SEAM: drop the frozen cloud-save bases between tests.
  @visibleForTesting
  static void resetExportStateForTesting() {
    _exportJobBases.clear();
  }

  /// TESTING SEAM: drop every in-memory value, leaving the persistent
  /// stores (SharedPreferences + secure storage) untouched.
  ///
  /// This reproduces a fresh process launch: static fields are back at
  /// their declaration defaults, and the next init() has to restore the
  /// saved pairing from storage exactly as the app does on a cold start.
  static void simulateColdStartForTesting() {
    _onlineToken = null;
    _phoneRefreshToken = null;
    _localToken = null;
    _cachedAccountId = null;

    _localAddress = null;
    _remoteAddress = null;
    _baseUrl = 'http://127.0.0.1:8000';
    _onlineBaseUrl = defaultOnlineBaseUrl;

    _setConnectionMode('offline');
    _selectedMethod = null;
    _switchInProgress = false;
    _lanFailure = null;
    _relayFailure = null;
    _quickTunnelFailure = null;

    _lastLocalSessionCheckTemporary = false;
    _lastRefreshUnreachable = false;
    lastOnlineCheck = 'ok';
    onlineUnreachable.value = false;
    connectionRestored.value = false;

    // P0-2: the evidence belonged to the session being cleared, and a
    // stale "reconnecting" would outlive the sign-out.
    reconnecting.value = false;
    _lastLaptopPayloadAt = null;
    _laptopTransfersInFlight = 0;

    _subscriptionPlan = 'Locked';
    _subscriptionStatus = 'inactive';
    _subscriptionIsTrial = false;
    _subscriptionTrialExpiresAt = null;
    _subscriptionTrialDaysRemaining = null;
    _subscriptionTrialEligible = false;
    _subscriptionCanBuyPremium = true;
    _subscriptionLastData = null;
    _subscriptionFetchedAt = null;

    _pairBase = null;
    _pairSessionId = null;
    _pairFingerprint = null;
    _pairExpectedCode = null;
    _pairMismatches = 0;
    lastPairError = null;
    lastPairInProgress = false;
    lastPairNeedsRestart = false;

    _localRenewalInFlight = null;
    _phoneRefreshInFlight = null;
  }

  // ------------------------------------------------------------
  // SECURE TOKEN STORAGE
  // ------------------------------------------------------------
  //
  // The three tokens (online access, phone refresh, laptop local)
  // are credentials and live in the platform keystore via
  // flutter_secure_storage - not in SharedPreferences, which is
  // plain text on disk. Non-secret settings (plan, status,
  // addresses) stay in SharedPreferences.
  //
  // Values are read from secure storage first; if absent, the old
  // SharedPreferences value is migrated across so an already
  // logged-in user is not signed out by this change.

  static const FlutterSecureStorage _secureStorage = FlutterSecureStorage();

  static const String _secureOnlineToken = 'online_auth_token';
  static const String _secureRefreshToken = 'phone_refresh_token';
  static const String _secureLocalToken = 'local_auth_token';

  /// TESTING SEAM: optional overrides for secure storage so tests can
  /// inspect actual stored values without a platform keystore.
  static Future<String?> Function(String)? _secureReadOverride;
  static Future<void> Function(String, String)? _secureWriteOverride;
  static Future<void> Function(String)? _secureDeleteOverride;

  /// TESTING SEAM: inject a mock secure storage for tests.
  static void setSecureStorageForTesting({
    Future<String?> Function(String)? read,
    Future<void> Function(String, String)? write,
    Future<void> Function(String)? delete,
  }) {
    _secureReadOverride = read;
    _secureWriteOverride = write;
    _secureDeleteOverride = delete;
  }

  /// TESTING SEAM: inject a mock http.Client so tests control every
  /// renewal request without touching the network.
  static void setHttpClientForTesting(http.Client client) {
    HttpPool.setClientForTesting(client);
  }

  /// TESTING SEAM: point the laptop/online base URLs at test hosts so a
  /// mis-scripted request fails fast instead of reaching a real server.
  static void setBaseUrlsForTesting({String? laptop, String? online}) {
    if (laptop != null) _baseUrl = laptop;
    if (online != null) _onlineBaseUrl = online;
  }

  /// TESTING SEAM: set the saved LAN address directly so tests can
  /// simulate a saved laptop address without calling init() or
  /// touching SharedPreferences.
  static void setLocalAddressForTesting(String? address) {
    _localAddress = address;
  }

  /// TESTING SEAM: run the production 401 handler so tests can verify
  /// credential clearing without driving a whole file request.
  static Future<bool> handleUnauthorizedForTesting() => _handleUnauthorized();

  static Future<void> _writeSecure(String key, String value) async {
    if (_secureWriteOverride != null) {
      await _secureWriteOverride!(key, value);
      return;
    }
    try {
      await _secureStorage.write(key: key, value: value);
    } catch (e) {
      if (kDebugMode) {
        print('ApiService: secure write failed for $key -> $e');
      }
    }
  }

  static Future<String?> _readSecure(String key) async {
    if (_secureReadOverride != null) {
      return await _secureReadOverride!(key);
    }
    try {
      return await _secureStorage.read(key: key);
    } catch (e) {
      if (kDebugMode) {
        print('ApiService: secure read failed for $key -> $e');
      }
      return null;
    }
  }

  static Future<void> _deleteSecure(String key) async {
    if (_secureDeleteOverride != null) {
      await _secureDeleteOverride!(key);
      return;
    }
    try {
      await _secureStorage.delete(key: key);
    } catch (e) {
      if (kDebugMode) {
        print('ApiService: secure delete failed for $key -> $e');
      }
    }
  }

  /// Read a token: secure storage first, else migrate from prefs.
  static Future<String?> _loadToken(
    String secureKey,
    SharedPreferences prefs,
  ) async {
    final secureValue = await _readSecure(secureKey);

    if (secureValue != null && secureValue.isNotEmpty) {
      return secureValue;
    }

    final legacyValue = prefs.getString(secureKey);

    if (legacyValue != null && legacyValue.isNotEmpty) {
      await _writeSecure(secureKey, legacyValue);
      await prefs.remove(secureKey);
      return legacyValue;
    }

    return null;
  }

  // ------------------------------------------------------------
  // PENDING PAYMENT REFERENCE (P5 #18)
  // ------------------------------------------------------------
  //
  // Persists an UNVERIFIED Paystack reference so a payment survives
  // an app restart. If the user pays and the app is killed before
  // verification completes, the reference is restored on next launch
  // and can still be verified. Cleared once the backend confirms.
  //
  // Stored in secure storage: a reference proves a payment, so it is
  // credential-adjacent and must not sit in plain-text prefs.

  static const String _securePendingReference = 'pending_payment_reference';

  static Future<void> savePendingPaymentReference(String reference) async {
    if (reference.isEmpty) return;
    await _writeSecure(_securePendingReference, reference);
  }

  static Future<String?> getPendingPaymentReference() async {
    final value = await _readSecure(_securePendingReference);

    if (value == null || value.isEmpty) return null;

    return value;
  }

  static Future<void> clearPendingPaymentReference() async {
    await _deleteSecure(_securePendingReference);
  }

  static String _subscriptionPlan = 'Locked';
  static String _subscriptionStatus = 'inactive';

  // Trial metadata is ADVISORY display state only. Entitlement is
  // decided by the Online Backend on every request; the app never
  // uses these values to grant access.
  static bool _subscriptionIsTrial = false;
  static String? _subscriptionTrialExpiresAt;
  static int? _subscriptionTrialDaysRemaining;

  // Backend-controlled marker (migration 0011). TRUE only for accounts
  // created after the rollout that have not activated a trial yet. The
  // app reads it to show the trial offer; the backend re-checks it on
  // activation, so this value can never grant a trial by itself.
  static bool _subscriptionTrialEligible = false;

  // Rule B hint from the backend: FALSE when Premium requires Basic
  // first. Fail-open on an absent field or a failed fetch — the
  // backend refuses the purchase either way, so a stale TRUE can only
  // cost a refused tap, never a wrong entitlement.
  static bool _subscriptionCanBuyPremium = true;

  static String get subscriptionPlan => _subscriptionPlan;
  static String get subscriptionStatus => _subscriptionStatus;
  static bool get subscriptionIsTrial => _subscriptionIsTrial;
  static bool get subscriptionTrialEligible => _subscriptionTrialEligible;
  static bool get subscriptionCanBuyPremium => _subscriptionCanBuyPremium;
  static String? get subscriptionTrialExpiresAt => _subscriptionTrialExpiresAt;
  static int? get subscriptionTrialDaysRemaining =>
      _subscriptionTrialDaysRemaining;

  /// Parses the backend's `can_buy_premium` hint.
  ///
  /// Only an explicit `false` hides the upgrade; a missing field
  /// (older backend) keeps it visible. The payment endpoint is the
  /// authority, so this is presentation only.
  static bool parseCanBuyPremium(Object? value) => value != false;

  static VoidCallback? onUnauthorized;

  /// D07b: called after the online service revoked this phone's
  /// sign-in (refresh-token reuse, or an invalid/expired refresh
  /// token). Every saved sign-in, including the laptop session, has
  /// already been cleared. main.dart sends the user to login.
  static VoidCallback? onSignedOut;

  /// D07a: result of the most recent online account check -
  /// 'ok', 'signed_out' or 'unreachable'. fetchSubscriptionStatus()
  /// keeps returning null for both failures; this tells them apart.
  static String lastOnlineCheck = 'ok';

  // ------------------------------------------------------------
  // F3 / PHASE 2: SUBSCRIPTION STATUS TTL
  // ------------------------------------------------------------
  //
  // ConnectionScreen fetches the plan first (A1), and resolveActiveUrl
  // fetches it AGAIN before opening remote access. Both run inside the
  // same startup second, so the second request was pure latency.
  //
  // fetchSubscriptionStatus() now returns the last SUCCESSFUL result
  // untouched for a short window. The Online Backend stays the only
  // authority: the window is deliberately short, it is bypassed by
  // forceRefresh (explicit "Try again" / plan-screen refreshes), and it
  // is never used to cache a FAILURE - an outage is always re-tested.
  // The value gates only whether resolution may TRY remote access; a
  // refused gate still means no remote access, and the laptop keeps
  // enforcing its own authorization on every request.
  static const Duration subscriptionStatusTtl = Duration(seconds: 90);
  static Map<String, dynamic>? _subscriptionLastData;
  static DateTime? _subscriptionFetchedAt;

  /// F5: one-shot flag that flips true the moment resolution turns a
  /// previously-offline session into a connected one, and false again
  /// whenever a resolution attempt ends offline. Tabs listen to it to
  /// refresh their laptop-backed data automatically instead of waiting
  /// for the next manual "Try again". It carries NO entitlement: the
  /// screens re-fetch real data when it fires.
  static final ValueNotifier<bool> connectionRestored =
      ValueNotifier<bool>(false);

  /// True while the online service cannot be reached. RootShell
  /// shows the "service unreachable" banner while this is true.
  static final ValueNotifier<bool> onlineUnreachable =
      ValueNotifier<bool>(false);

  /// P0-2: true while a health probe has failed but the laptop is still
  /// demonstrably alive, so the app re-checks instead of declaring it
  /// gone. Mutually exclusive with [isOffline] by construction: the
  /// offline verdict clears this flag.
  static final ValueNotifier<bool> reconnecting = ValueNotifier<bool>(false);

  /// How long a payload from the laptop keeps counting as proof of life.
  ///
  /// Sized well above the widest probe budget ([healthProbeTimeout]) so a
  /// single busy-link probe can never expire the evidence it is allowed
  /// to rely on.
  static const Duration livenessEvidenceWindow = Duration(seconds: 30);

  /// Probe budget while bytes are in flight: a busy link answers the
  /// health request late, not never.
  static const Duration _busyProbeTimeout = Duration(seconds: 12);

  /// The probe budget used by the periodic verifier.
  static const Duration _idleProbeTimeout = Duration(seconds: 3);

  /// When the laptop last sent anything we accepted as an answer.
  static DateTime? _lastLaptopPayloadAt;

  /// Transfers currently reading from or writing to the laptop.
  static int _laptopTransfersInFlight = 0;

  /// True when the laptop answered within [livenessEvidenceWindow].
  ///
  /// A health probe is one question; bytes actually arriving is a
  /// stronger answer to the same question. This is the only reason the
  /// app is allowed to withhold an offline verdict from a failed probe.
  static bool get hasFreshLaptopEvidence {
    final at = _lastLaptopPayloadAt;
    if (at == null) return false;
    return DateTime.now().difference(at) < livenessEvidenceWindow;
  }

  /// True when a failed probe must not be turned into "laptop offline".
  static bool get shouldHoldOffOfflineVerdict => hasFreshLaptopEvidence;

  /// True while a download or upload against the laptop is running.
  static bool get hasActiveLaptopTransfer => _laptopTransfersInFlight > 0;

  /// How long the next health probe may take.
  static Duration get healthProbeTimeout =>
      hasActiveLaptopTransfer ? _busyProbeTimeout : _idleProbeTimeout;

  /// How long a laptop DATA request (a folder listing, a browse page, a
  /// recents page, storage/system info) may take.
  ///
  /// Same policy as [healthProbeTimeout]: while bytes are in flight the
  /// 15 s idle budget that is right for an unloaded link turns a relay
  /// transfer behind bulk DATA into "unreachable" for a read that is
  /// merely queued. A dead laptop still fails inside the idle budget,
  /// because the wide budget only applies while a transfer is running.
  static Duration get dataRequestTimeout =>
      hasActiveLaptopTransfer ? _busyDataRequestTimeout : _idleDataRequestTimeout;

  /// Data-request budget while bytes are in flight. Measured worst-case
  /// relay delivery for a small request behind a running transfer was
  /// ~37 s (RELAY_TRANSFER_UI_LATENCY_FINDINGS.md §2), so 45 s leaves
  /// margin for the same queue depth on a bigger file.
  static const Duration _busyDataRequestTimeout = Duration(seconds: 45);

  /// Data-request budget on an idle link.
  static const Duration _idleDataRequestTimeout = Duration(seconds: 15);

  /// Records that the laptop just answered. Clears [reconnecting]: proof
  /// of life is exactly what that state was waiting for.
  static void noteLaptopPayload() {
    _lastLaptopPayloadAt = DateTime.now();
    if (reconnecting.value) reconnecting.value = false;
  }

  /// Marks the start of a laptop transfer (widens [healthProbeTimeout]).
  static void beginLaptopTransfer() {
    _laptopTransfersInFlight++;
  }

  /// Marks the end of a laptop transfer. Never goes negative, so a
  /// mismatched end cannot leave the probe budget permanently widened.
  static void endLaptopTransfer() {
    if (_laptopTransfersInFlight > 0) _laptopTransfersInFlight--;
  }

  @visibleForTesting
  static void setLaptopEvidenceForTesting({
    DateTime? lastPayloadAt,
    int transfersInFlight = 0,
  }) {
    _lastLaptopPayloadAt = lastPayloadAt;
    _laptopTransfersInFlight = transfersInFlight < 0 ? 0 : transfersInFlight;
  }

  @visibleForTesting
  static void setConnectionModeForTesting(String mode) {
    _setConnectionMode(mode);
  }

  /// Set when the last refresh failed because the online service
  /// could not be reached, rather than because it refused.
  static bool _lastRefreshUnreachable = false;

  /// D54: readable reason for the last failed pairLaptop() call.
  static String? lastPairError;

  /// Package B: true only when the laptop answered
  /// `pairing_in_progress`. Another pairing transaction is already
  /// running. This is a busy state, never removal: the screen offers
  /// no Reactivate and no automatic retry.
  static bool lastPairInProgress = false;

  static bool _signingOut = false;

  static bool get hasOnlineToken =>
      _onlineToken != null && _onlineToken!.isNotEmpty;

  static void _setOnlineCheck(String state) {
    lastOnlineCheck = state;
    onlineUnreachable.value = state == 'unreachable';
  }

  static String? _localAddress;
  static String? _remoteAddress;
  static String _connectionMode = 'offline';

  /// Bumped whenever the active transport may have changed (mode, base URL
  /// or the method it maps to). The HomeTab card and the manual connection
  /// tiles both listen to this, so neither can show a state the service does
  /// not have: one source of truth, one notification.
  static final ValueNotifier<int> connectionStateChanges =
      ValueNotifier<int>(0);

  static void _setConnectionMode(String mode) {
    _connectionMode = mode;
    connectionStateChanges.value++;
  }

  /// The transport actually in use right now, or null when offline.
  ///
  /// This is the single derivation the card, the tiles and [connectionType]
  /// all read; it mirrors the base URL the requests really go to.
  static ConnectionMethod? get activeConnectionMethod {
    switch (_connectionMode) {
      case 'local':
        return ConnectionMethod.lan;
      case 'remote':
        if (_baseUrl.startsWith('https://')) {
          return ConnectionMethod.quickTunnel;
        }
        if (_baseUrl.startsWith('http://127.0.0.1') ||
            _baseUrl.startsWith('http://localhost')) {
          return ConnectionMethod.relay;
        }
        return null;
      default:
        return null;
    }
  }

  /// The method the user most recently asked to connect via, or null when
  /// no manual selection has been made.
  static ConnectionMethod? _selectedMethod;

  /// True while a manual connection attempt is in flight. Taps on any
  /// option are ignored while this is true, and the flag clears on success
  /// or failure so the next attempt can proceed.
  static bool _switchInProgress = false;

  /// Shared resolution lock: serialises concurrent callers of
  /// [resolveActiveUrl] so an older asynchronous operation cannot
  /// overwrite a newer successful result. A caller that arrives while a
  /// resolution is in flight waits for that one to finish and returns its
  /// result instead of starting a second, competing resolution.
  static Completer<bool>? _resolveFlight;

  /// Per-method state for the UI. Drives the connection tiles in HomeTab.
  static final ValueNotifier<ManualConnectionState> manualLanState =
      ValueNotifier<ManualConnectionState>(ManualConnectionState(
    method: ConnectionMethod.lan,
    status: ManualConnectionStatus.available,
  ));
  static final ValueNotifier<ManualConnectionState> manualRelayState =
      ValueNotifier<ManualConnectionState>(ManualConnectionState(
    method: ConnectionMethod.relay,
    status: ManualConnectionStatus.available,
  ));
  static final ValueNotifier<ManualConnectionState> manualQuickTunnelState =
      ValueNotifier<ManualConnectionState>(ManualConnectionState(
    method: ConnectionMethod.quickTunnel,
    status: ManualConnectionStatus.available,
  ));

  /// Last failure message for each method, shown under its tile.
  static String? _lanFailure;
  static String? _relayFailure;
  static String? _quickTunnelFailure;

  /// The connection type the user manually selected, exposed for UI display.
  static ConnectionMethod? get selectedManualMethod => _selectedMethod;

  /// Whether a manual connection attempt is currently running.
  static bool get manualSwitchInProgress => _switchInProgress;

  /// Failure message for each method (null when none).
  static String? get lanFailure => _lanFailure;
  static String? get relayFailure => _relayFailure;
  static String? get quickTunnelFailure => _quickTunnelFailure;

  /// Human-readable label for each connection method.
  static String manualMethodLabel(ConnectionMethod method) {
    switch (method) {
      case ConnectionMethod.lan:
        return 'LAN';
      case ConnectionMethod.relay:
        return 'Remote (Primary)';
      case ConnectionMethod.quickTunnel:
        return 'Remote (Secondary)';
    }
  }

  /// Icon for each connection method.
  static IconData manualMethodIcon(ConnectionMethod method) {
    switch (method) {
      case ConnectionMethod.lan:
        return LucideIcons.wifi;
      case ConnectionMethod.relay:
        return LucideIcons.server;
      case ConnectionMethod.quickTunnel:
        return LucideIcons.cloud;
    }
  }

// Item 3A: observability only, never an authorization source.
  static final ValueNotifier<int> notificationConnectionChecks =
      ValueNotifier<int>(0);
  static final ValueNotifier<int> notificationSessionChanges =
      ValueNotifier<int>(0);
  static bool get hasLaptopToken =>
      _localToken != null && _localToken!.isNotEmpty;

  static const String _savedLocalAddressKey = 'saved_local_address';

  /// Online account id that most recently signed in on this phone.
  /// Used only to decide whether a laptop pairing belongs to the
  /// account that is signing in now.
  static const String _signedInUserIdKey = 'last_signed_in_online_user_id';

  /// Last account id learned from a sign-in or init. Never an
  /// authorization source; only [currentAccountIdSync] fallback.
  static String? _cachedAccountId;

  /// Reads the `user_id` claim from a saved access token without
  /// verifying it. Used only to label which account owns the saved
  /// laptop pairing; every authorization check stays server-side.
  static String? _userIdFromJwt(String token) {
    try {
      final parts = token.split('.');

      if (parts.length != 3) return null;

      final payload = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );

      if (payload is Map && payload['user_id'] != null) {
        return payload['user_id'].toString();
      }
    } catch (_) {
      // Not a JWT, or no user_id claim: leave it unset.
    }

    return null;
  }

  /// Synchronous form of [currentAccountId] for callers that must record
  /// ownership at the instant a transfer is enqueued (the enqueue API is
  /// synchronous). Production access tokens carry a `user_id` claim, so
  /// this normally needs no storage read; [_cachedAccountId] covers the
  /// opaque-token test seam and the saved id read during init.
  static String? get currentAccountIdSync {
    final source = _onlineToken;

    if (source == null || source.isEmpty) return null;

    final fromToken = _userIdFromJwt(source);

    if (fromToken != null && fromToken.isNotEmpty) return fromToken;

    return _cachedAccountId;
  }

  /// The account whose credentials the phone is using right now, or
  /// null when no account can be identified.
  ///
  /// Bookkeeping only, same trust model as [_userIdFromJwt]: the token's
  /// unverified `user_id` claim when it has one, otherwise the id saved
  /// by the last sign-in. This decides which LOCAL device identity is
  /// ours - it never authorizes a request, because the backend re-checks
  /// every one.
  static Future<String?> currentAccountId({String? token}) async {
    final source = token ?? _onlineToken;

    final fromToken = source == null ? null : _userIdFromJwt(source);

    if (fromToken != null && fromToken.isNotEmpty) return fromToken;

    final prefs = await SharedPreferences.getInstance();

    final saved = prefs.getString(_signedInUserIdKey);

    return (saved == null || saved.isEmpty) ? null : saved;
  }

  /// Keeps the one-time laptop pairing bound to its account.
  ///
  /// Signing out deliberately keeps the laptop pairing, and signing
  /// back into the SAME account must keep it too. A DIFFERENT account
  /// signing in on the same phone must not inherit the previous
  /// account's laptop session or saved laptop address, so those are
  /// cleared only when the account id actually changes.
  static Future<void> _bindSignedInAccount(Map<String, dynamic> data) async {
    final user = data['user'];
    final id =
        (user is Map && user['id'] != null) ? user['id'].toString() : null;

    if (id == null || id.isEmpty) return;

    _cachedAccountId = id;

    try {
      final prefs = await SharedPreferences.getInstance();
      final previous = prefs.getString(_signedInUserIdKey);

      if (previous != null && previous != id) {
        _localToken = null;
        await _deleteSecure(_secureLocalToken);
        _localAddress = null;
        await prefs.remove(_savedLocalAddressKey);
        _clearImageCache();
        AppLog.i(
          'ApiService',
          'Different online account signed in; laptop pairing cleared.',
        );
      }

      await prefs.setString(_signedInUserIdKey, id);
    } catch (e) {
      // Never fail a successful sign-in over this bookkeeping. The
      // laptop still enforces its own device/account checks.
      AppLog.w('ApiService', 'Could not bind the signed-in account: $e');
    }
  }

  static String get connectionMode => _connectionMode;

  /// Detailed connection type for UI display.
  /// Returns: 'LAN', 'RELAY', 'QUICK TUNNEL', 'OFFLINE', or 'UNKNOWN'
  static String get connectionType {
    switch (_connectionMode) {
      case 'local':
        return 'LAN';
      case 'remote':
        // One derivation with the tiles: only a transport that
        // [activeConnectionMethod] can name gets its own label.
        final method = activeConnectionMethod;
        if (method == ConnectionMethod.quickTunnel) {
          return 'QUICK TUNNEL';
        }
        if (method == ConnectionMethod.relay) {
          return 'RELAY';
        }
        return 'REMOTE';
      case 'offline':
        return 'OFFLINE';
      default:
        return 'UNKNOWN';
    }
  }

  /// True while a laptop address is usable.
  static bool get isConnected => _connectionMode != 'offline';

  /// True when the last resolution failed to find the laptop.
  static bool get isOffline => _connectionMode == 'offline';

  /// The address currently in use, or null when offline.
  static String? get activeBaseUrl =>
      _connectionMode == 'offline' ? null : _baseUrl;

  /// The production online endpoint. A normal build always uses it.
  static const String productionOnlineBaseUrl =
      'https://j-cloud-online.fastapicloud.dev';

  /// Build-time staging override (Package D decision D2).
  ///
  /// A staging build passes
  /// `--dart-define=JCLOUD_ONLINE_BASE_URL=https://<staging-host>`.
  /// It is ignored in release mode, so a define can never redirect a shipped
  /// build, and a malformed value falls back to production instead of sending
  /// credentials to whatever the define happens to contain.
  static const String _onlineBaseUrlDefine =
      String.fromEnvironment('JCLOUD_ONLINE_BASE_URL');

  static String get defaultOnlineBaseUrl {
    if (kReleaseMode || _onlineBaseUrlDefine.isEmpty) {
      return productionOnlineBaseUrl;
    }
    final uri = Uri.tryParse(_onlineBaseUrlDefine);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      if (kDebugMode) {
        print('ApiService: ignoring malformed JCLOUD_ONLINE_BASE_URL define');
      }
      return productionOnlineBaseUrl;
    }
    return _onlineBaseUrlDefine.replaceFirst(RegExp(r'/+$'), '');
  }

  /// True when this build was pointed at a staging endpoint on purpose.
  static bool get _stagingOnlineOverrideActive =>
      defaultOnlineBaseUrl != productionOnlineBaseUrl;

  static String _onlineBaseUrl = defaultOnlineBaseUrl;
  static String get onlineBaseUrl => _onlineBaseUrl;

  static String? get localAddress => _localAddress;

  static String? get remoteAddress => _remoteAddress;

  // True when the last hasValidLocalSession() call could not reach a
  // definitive answer because of a temporary network problem (timeout,
  // socket error, 429/5xx before renewal). False after any definitive
  // answer (200, 403/404, or renewal succeeded/failed). Callers use this
  // to avoid showing "not paired" when the real problem is temporary
  // unavailability.
  static bool get lastLocalSessionCheckTemporary =>
      _lastLocalSessionCheckTemporary;

  static bool _lastLocalSessionCheckTemporary = false;

  /// How the last local-session renewal failed, or null when it succeeded.
  ///
  /// [_handleUnauthorized] already classifies renewal failures as temporary
  /// (network / 5xx / 429) or permanent (revocation / invalid session). The
  /// caller must keep that distinction: a temporary renewal failure is not
  /// proof that the pairing is gone.
  static RenewalFailureKind? _lastLocalRenewalFailureKind;

  static String get baseUrl => _baseUrl;

  static String? get token => _onlineToken;

  // ------------------------------------------------------------
  // SAVED LOCAL ADDRESS
  // ------------------------------------------------------------

  static Future<void> _saveLocalAddress(
    String address,
  ) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(
      _savedLocalAddressKey,
      address,
    );
  }

  // ------------------------------------------------------------
  // INITIALIZATION
  // ------------------------------------------------------------

  static Future<bool> init() async {
    AppLog.i('ApiService', 'Initializing…');

    // Load saved preferences FIRST.
    final prefs = await SharedPreferences.getInstance();

    // Online backend address
    final savedOnlineAddr = prefs.getString('online_backend_address');

    if (!_stagingOnlineOverrideActive &&
        savedOnlineAddr != null &&
        savedOnlineAddr.isNotEmpty) {
      _onlineBaseUrl = savedOnlineAddr;
    }

    // Load the three tokens from secure storage, migrating any
    // value still held in SharedPreferences from before this change.
    _onlineToken = await _loadToken(_secureOnlineToken, prefs);

    // Bookkeeping only: remember which account these saved credentials
    // belong to, so a later DIFFERENT account signing in does not reuse
    // this account's laptop pairing. An unverified read of the JWT
    // claim is sufficient here; no authorization decision uses it.
    if (_onlineToken != null &&
        _onlineToken!.isNotEmpty &&
        prefs.getString(_signedInUserIdKey) == null) {
      final savedId = _userIdFromJwt(_onlineToken!);

      if (savedId != null) {
        await prefs.setString(_signedInUserIdKey, savedId);
      }
    }

    _cachedAccountId = (_onlineToken == null || _onlineToken!.isEmpty)
        ? null
        : (_userIdFromJwt(_onlineToken!) ??
            prefs.getString(_signedInUserIdKey));

    _phoneRefreshToken = await _loadToken(_secureRefreshToken, prefs);

    _localToken = await _loadToken(_secureLocalToken, prefs);

    // Load subscription state
    _subscriptionPlan = prefs.getString('subscription_plan') ?? 'Locked';

    _subscriptionStatus = prefs.getString('subscription_status') ?? 'inactive';

    // Older builds wrote this flag with setString(...), so an existing
    // install can hold a String here. Reading it with getBool() throws a
    // type-cast error and aborts startup, so accept both shapes and
    // migrate the value in memory.
    final savedIsTrial = prefs.get('subscription_is_trial');

    _subscriptionIsTrial = savedIsTrial is bool
        ? savedIsTrial
        : savedIsTrial?.toString() == 'true';

    _subscriptionTrialExpiresAt = prefs.getString(
      'subscription_trial_expires_at',
    );

    _subscriptionTrialDaysRemaining = prefs.getInt(
      'subscription_trial_days_remaining',
    );

    _subscriptionTrialEligible =
        prefs.getBool('subscription_trial_eligible') ?? false;

    // Load saved addresses using the same keys
    // that the app uses when saving them.
    _localAddress = prefs.getString(_savedLocalAddressKey);

    _remoteAddress = prefs.getString('remote_address');

    // S9: Wi-Fi uses https://<ip>:8443 and the paired laptop's pin.
    // An old http://...:8000 address, or any address without a pin,
    // is dropped; pairing finds the laptop again.
    await LaptopTrust.load();

    final savedLocal = _localAddress;

    if (savedLocal != null &&
        (!LaptopTrust.hasPin || !savedLocal.startsWith('https://'))) {
      _localAddress = null;

      await prefs.remove(_savedLocalAddressKey);
    }

    AppLog.d(
      'ApiService',
      'Online token exists: ${_onlineToken != null}',
    );

    AppLog.d(
      'ApiService',
      'Local token exists: ${_localToken != null}',
    );

    AppLog.d(
      'ApiService',
      'Subscription: $_subscriptionPlan / $_subscriptionStatus',
    );

    return true;
  }

  // ------------------------------------------------------------
  // REMOTE ADDRESS
  // ------------------------------------------------------------

  /// True when this phone holds a laptop pairing credential.
  ///
  /// Remote transports (relay and Quick Tunnel) are refused without it: a
  /// signed-in account alone must never open a connection to the laptop.
  /// The laptop session token is the credential the laptop itself enforces
  /// (`require_auth`), and [init] already uses the TLS pin to decide whether
  /// a saved LAN address survives; requiring the pin here as well would strand
  /// a phone whose token survived but whose pin did not.
  static bool get _remoteTransportAllowed =>
      _localToken != null && _localToken!.isNotEmpty;

  /// Relay candidate for remote access: opens or reuses a relay session and
  /// returns its local proxy base URL, or null when relay is not possible.
  ///
  /// It deliberately makes no health decision; the resolver probes the URL
  /// so a dead relay can fall through to the Quick Tunnel.
  static Future<String?> _relayRemoteAddress() async {
    if (!_remoteTransportAllowed) {
      AppLog.w(
        'ApiService',
        'No paired laptop; remote access is not available.',
      );

      return null;
    }

    try {
      final relayUrl = await RelayService.ensureRelayBaseUrl();

      if (relayUrl == null || relayUrl.isEmpty) return null;

      AppLog.i('ApiService', 'Relay tunnel established -> $relayUrl');

      // Relay traffic is already encrypted end to end at the mux
      // layer; do not apply or expect HTTP E2E there.
      _clearTunnelE2eKey();

      return relayUrl;
    } catch (e) {
      AppLog.w('ApiService', 'Relay candidate failed (${e.runtimeType})');

      return null;
    }
  }

  /// Quick Tunnel candidate: the laptop's Cloudflare tunnel URL.
  ///
  /// The URL and the tunnel E2E key come from the SAME device row, over the
  /// account-authenticated online channel, so a key can never be paired with
  /// another laptop's host. No relay session is attempted here.
  static Future<String?> _fetchTunnelAddress() async {
    if (!_remoteTransportAllowed) {
      AppLog.w(
        'ApiService',
        'No paired laptop; remote access is not available.',
      );

      return null;
    }

    try {
      if (_onlineToken == null || _onlineToken!.isEmpty) {
        AppLog.w(
          'ApiService',
          'No online token. Cannot get remote address.',
        );

        return null;
      }

      AppLog.d('ApiService', 'Asking Online Backend for laptop…');

      final response = await _onlineGet(
        '/api/v1/devices',
      );

      if (response == null) {
        AppLog.w('ApiService', 'Could not reach Online Backend.');

        return null;
      }

      AppLog.d('ApiService', 'Devices response -> ${response.statusCode}');

      // -------------------------------------------------
      // Request failed
      // -------------------------------------------------

      if (response.statusCode != 200) {
        AppLog.body('ApiService', 'Failed to get devices ->', response.body);

        return null;
      }

      final data = jsonDecode(
        response.body,
      );

      final devices = data['devices'];

      if (devices is! List || devices.isEmpty) {
        AppLog.w('ApiService', 'No registered laptops found.');

        return null;
      }

      for (final device in devices) {
        final tunnelUrl = device['tunnel_url'];

        if (tunnelUrl != null && tunnelUrl.toString().isNotEmpty) {
          final url = _formatUrl(
            tunnelUrl.toString(),
          );

          // Capture the tunnel key from the SAME row that supplied the
          // URL. It is minted by the backend and delivered here, over
          // the online channel — never through the tunnel.
          final key = RelayE2e.decodeKey(
            device['tunnel_e2e_key'] as String?,
          );

          if (key != null) {
            _tunnelE2EKey = key;
            _tunnelE2EEpoch = (device['tunnel_e2e_epoch'] as int?) ?? 0;
            _tunnelE2eHost = Uri.tryParse(url)?.host;

            AppLog.i(
              'ApiService',
              'Tunnel E2E ready, epoch=$_tunnelE2EEpoch',
            );
          } else {
            // Older laptop build: no key issued yet. Stay plaintext
            // until the backend/laptop side has rolled out.
            _clearTunnelE2eKey();
          }

          AppLog.i(
              'ApiService', 'Remote laptop found via tunnel fallback -> $url');

          return url;
        }
      }

      AppLog.w('ApiService', 'Laptop has no tunnel URL.');
    } catch (e) {
      AppLog.e('ApiService', 'Remote address lookup failed', error: e);
    }

    return null;
  }

  static void _clearTunnelE2eKey() {
    _tunnelE2EKey = null;
    _tunnelE2EEpoch = 0;
    _tunnelE2eHost = null;
    _tunnelCipher = null;
    _tunnelCipherKey = null;
  }

  /// Re-read the laptop's tunnel key from the online backend.
  ///
  /// The episode changes when the laptop re-registers (a new Quick
  /// Tunnel URL), so a stale key is expected rather than exceptional.
  /// Returns true when a key was found.
  static Future<bool> _refreshTunnelE2eKey() async {
    try {
      final response = await _onlineGet('/api/v1/devices');

      if (response == null || response.statusCode != 200) {
        return false;
      }

      final data = jsonDecode(response.body);
      final devices = data is Map ? data['devices'] : null;

      if (devices is! List) {
        return false;
      }

      final currentHost = Uri.tryParse(_baseUrl)?.host;

      for (final device in devices) {
        if (device is! Map) continue;

        final key = RelayE2e.decodeKey(device['tunnel_e2e_key'] as String?);

        if (key == null) continue;

        final tunnelUrl = device['tunnel_url']?.toString();
        final tunnelHost = tunnelUrl == null || tunnelUrl.isEmpty
            ? null
            : Uri.tryParse(_formatUrl(tunnelUrl))?.host;

        // Bind to the host this session actually uses, so a second
        // laptop's key can never be applied to this one.
        if (currentHost != null &&
            tunnelHost != null &&
            currentHost != tunnelHost) {
          continue;
        }

        _tunnelE2EKey = key;
        _tunnelE2EEpoch = (device['tunnel_e2e_epoch'] as int?) ?? 0;
        _tunnelE2eHost = tunnelHost ?? currentHost;

        AppLog.i(
          'ApiService',
          'Tunnel E2E key refreshed, epoch=$_tunnelE2EEpoch',
        );

        return true;
      }
    } catch (e) {
      AppLog.w('ApiService', 'Tunnel E2E key refresh failed: $e');
    }

    return false;
  }

  static Future<bool> hasValidLocalSession() async {
    if (_localToken == null || _localToken!.isEmpty) {
      _lastLocalSessionCheckTemporary = false;
      return false;
    }

    try {
      var res = await _pooled
          .get(
            Uri.parse('$_baseUrl/api/v1/system/info'),
            headers: _authHeaders(),
          )
          .timeout(_localSessionProbeTimeout);

      if (kDebugMode) {
        print(
          'MY CLOUD: Local session check → ${res.statusCode}',
        );
      }

      // Persistent pairing: an expired LOCAL session is renewable. Treat
      // a 401 as "renew, then retry" instead of "not paired", so closing
      // and reopening the app never sends the user back to pairing.
      // 403/404 stay unrenewable here (revoked / wrong device): the
      // caller shows the pairing path for those.
      if (res.statusCode == 401) {
        final renewed = await _handleUnauthorized();

        if (!renewed) {
          // The renewal layer distinguishes a temporary outage from a
          // confirmed invalidation. A 503/429/5xx there means "could not
          // verify right now", not "this phone was never paired".
          _lastLocalSessionCheckTemporary =
              _lastLocalRenewalFailureKind == RenewalFailureKind.temporary;
          return false;
        }

        res = await _pooled
            .get(
              Uri.parse('$_baseUrl/api/v1/system/info'),
              headers: _authHeaders(),
            )
            .timeout(_localSessionProbeTimeout);

        if (kDebugMode) {
          print(
            'MY CLOUD: Local session check after renewal → ${res.statusCode}',
          );
        }
      }

      // A laptop that lost its own online sign-in answers 5xx. The only
      // legitimate way it recovers that sign-in is the existing local
      // renewal flow, which proves account/device ownership with this
      // phone's online token. Try it once before giving up; a successful
      // renewal also re-issues the laptop's refresh token.
      if (res.statusCode >= 500 &&
          _onlineToken != null &&
          _onlineToken!.isNotEmpty &&
          _localToken != null &&
          _localToken!.isNotEmpty) {
        final renewal = await renewLocalSession();

        if (renewal.success) {
          res = await _pooled
              .get(
                Uri.parse('$_baseUrl/api/v1/system/info'),
                headers: _authHeaders(),
              )
              .timeout(_localSessionProbeTimeout);

          if (kDebugMode) {
            print(
              'MY CLOUD: Local session check after sign-in recovery → '
              '${res.statusCode}',
            );
          }

          _lastLocalSessionCheckTemporary =
              _isTemporaryLocalSessionStatus(res.statusCode);
          return res.statusCode == 200;
        }

        if (renewal.kind == RenewalFailureKind.temporary) {
          _lastLocalSessionCheckTemporary = true;
          return false;
        }

        // A permanent renewal verdict (revoked / wrong account / phone
        // sign-in refused) is authoritative: the earlier 5xx only said
        // the laptop could not answer, while this answer establishes
        // that the pairing cannot be used. Clear it exactly as the 401
        // path does, and never present it as a temporary outage.
        _lastLocalRenewalFailureKind = RenewalFailureKind.permanent;
        _lastLocalSessionCheckTemporary = false;
        _localToken = null;
        await _deleteSecure(_secureLocalToken);
        _clearImageCache();
        if (onUnauthorized != null) {
          onUnauthorized!();
        }
        return false;
      }

      // A 5xx/429/408 says the laptop (or something in front of it) could
      // not answer definitively; it is never evidence that pairing was
      // lost. 403/404 stay permanent, and 200 is the only success.
      if (res.statusCode == 200) {
        try {
          final info = jsonDecode(res.body) as Map<String, dynamic>?;
          if (info?['online_signin'] == 'unavailable') {
            maybeRenewLocalSessionForCloudOffline();
          }
        } catch (_) {
          // Malformed body: nothing to observe; continue as before.
        }
      }

      _lastLocalSessionCheckTemporary =
          _isTemporaryLocalSessionStatus(res.statusCode);
      return res.statusCode == 200;
    } catch (e) {
      if (kDebugMode) {
        print(
          'j-CLOUD: Local session check failed → $e',
        );
      }

      _lastLocalSessionCheckTemporary = true;
      return false;
    }
  }

  /// True for HTTP statuses that mean "no definitive answer right now".
  ///
  /// These must drive the temporary "could not verify" UI state, never
  /// the pairing prompt: a proxy/server outage, throttling or a request
  /// timeout says nothing about whether this phone is paired.
  static bool _isTemporaryLocalSessionStatus(int status) =>
      status == 408 || status == 425 || status == 429 || status >= 500;

  // ------------------------------------------------------------
  // LAN DISCOVERY
  // ------------------------------------------------------------

  /// F8: one cheap reachability probe for the periodic verifier.
  ///
  /// The full resolver re-checks the saved address, sweeps the LAN and
  /// consults the Online Backend — correct when something actually
  /// moved, expensive for a periodic tick that almost never finds any
  /// change. This probe answers "is the current address still alive"
  /// with the same health request the resolver's first step uses. It is
  /// strictly a SCOUT: a false answer only triggers one extra full
  /// resolve via ConnectivityService; it never changes which address or
  /// session the app trusts.
  /// Upper bound on how long a helper waits for a resolution that is
  /// ALREADY in flight. A resolution is a bounded series of network
  /// probes, but a wedged socket must never stall a LAN recovery probe
  /// or the laptop-restart poller indefinitely.
  static const Duration _inFlightResolutionWait = Duration(seconds: 8);

  static Future<bool> quickReachabilityProbe() async {
    if (_connectionMode == 'offline') return false;

    // P0-2: the probe budget follows the load on the link. During a
    // transfer the same 3 s budget that is right for an idle session
    // turns into "the laptop is gone" for a link that is merely busy.
    return _checkHealth(_baseUrl, timeout: healthProbeTimeout);
  }

  /// Probe the saved laptop LAN address for recovery.
  ///
  /// Called by ConnectivityService's periodic verifier when the active
  /// connection is Relay or Quick Tunnel. If the saved LAN address
  /// responds, the active URL, connection mode and method are switched
  /// back to LAN and the relay session is shut down.
  ///
  /// Returns true when the active connection is now LAN, false otherwise.
  static Future<bool> probeSavedLanAddress() async {
    if (_localAddress == null || _localAddress!.isEmpty) return false;

    // G: never let a recovery probe interleave with a resolution that is
    // already deciding which address to trust. Writing state from here
    // mid-resolution would be overwritten by that older flight a moment
    // later. Wait for it (bounded) and report what it settled on.
    final inFlight = _resolveFlight;

    if (inFlight != null) {
      try {
        await inFlight.future.timeout(
          _inFlightResolutionWait,
          onTimeout: () => false,
        );
      } catch (_) {
        // A resolution that failed still owns the decision; fall through
        // to reading the state it left behind.
      }

      return _connectionMode == 'local';
    }

    final works = await _checkHealth(_localAddress!);

    if (!works) return false;

    // LAN recovered: switch back to it.
    _baseUrl = _localAddress!;
    _setConnectionMode('local');
    _markMethodConnected('local');

    // Shut down the now-unnecessary relay session.
    try {
      await RelayService.shutdown();
    } catch (_) {}

    AppLog.i(
      'ApiService',
      'LAN recovered; switched back to $_localAddress.',
    );

    return true;
  }

  /// Measures the connection latency to the active laptop endpoint.
  /// Returns latency in milliseconds, or null if offline/failed.
  static Future<int?> measureConnectionLatency() async {
    if (_connectionMode == 'offline' || _baseUrl.isEmpty) return null;

    try {
      final stopwatch = Stopwatch()..start();
      final res = await _pooled
          .get(
            Uri.parse('$_baseUrl/api/v1/health'),
          )
          .timeout(const Duration(seconds: 5));
      stopwatch.stop();

      if (res.statusCode == 200) {
        return stopwatch.elapsedMilliseconds;
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  /// Waits for the laptop to come back after a restart by polling its
  /// current base URL health endpoint until it answers or [timeout]
  /// elapses. Re-reads [_baseUrl] on each iteration so a concurrent
  /// resolution that switches the URL is picked up.
  static Future<bool> waitForLaptopRestart({
    Duration timeout = const Duration(seconds: 30),
    Duration interval = const Duration(seconds: 2),
  }) async {
    // F/G: this poller must not pass judgement on an address that a
    // resolution already in flight is about to replace, and it must not
    // spend its budget probing a stale URL. Wait for that earlier flight
    // to settle first; a flight started later is picked up by the
    // re-read of [_baseUrl] inside the loop below.
    final inFlight = _resolveFlight;

    if (inFlight != null) {
      try {
        await inFlight.future.timeout(
          _inFlightResolutionWait,
          onTimeout: () => false,
        );
      } catch (_) {
        // A failed resolution is not this poller's problem: the loop
        // below still probes whatever address is current.
      }
    }

    final stopwatch = Stopwatch()..start();

    while (stopwatch.elapsed < timeout) {
      if (_baseUrl.isNotEmpty && await _checkHealth(_baseUrl)) {
        return true;
      }

      await Future.delayed(interval);
    }

    return false;
  }

  static Future<String?> discoverLaptop() async {
    AppLog.d('ApiService', 'Scanning local network…');

    // S9: without a paired laptop's pin no Wi-Fi laptop can be
    // trusted, so do not scan; pairing finds the laptop itself.
    if (!LaptopTrust.hasPin) {
      AppLog.d('ApiService', 'No paired laptop yet; skipping Wi-Fi scan.');

      return null;
    }

    try {
      final localAddress = await _getLocalIpAddress();

      if (localAddress == null) {
        AppLog.w('ApiService', 'Could not determine phone IP address.');

        return null;
      }

      final parts = localAddress.split('.');

      if (parts.length != 4) {
        AppLog.w('ApiService', 'Invalid local IP: $localAddress');

        return null;
      }

      final subnet = '${parts[0]}.${parts[1]}.${parts[2]}';

      AppLog.d('ApiService', 'Phone IP = $localAddress');

      AppLog.d('ApiService', 'Detected subnet = $subnet');

      // Scan the LAN in small batches.
      for (int start = 200; start <= 220; start += 20) {
        final futures = <Future<String?>>[];

        final end = (start + 19).clamp(1, 254);

        for (int host = start; host <= end; host++) {
          final ip = '$subnet.$host';

          futures.add(
            _checkLaptop(ip),
          );
        }

        final results = await Future.wait(futures);

        for (final result in results) {
          if (result != null) {
            AppLog.i('ApiService', 'Laptop found at $result');

            return result;
          }
        }
      }

      AppLog.w('ApiService', 'No laptop found on local network.');

      return null;
    } catch (e) {
      AppLog.e('ApiService', 'Discovery failed', error: e);

      return null;
    }
  }

  // ------------------------------------------------------------
  // GET PHONE IP
  // ------------------------------------------------------------

  static Future<String?> _getLocalIpAddress() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );

      // Prefer the phone's local-network interface. Android lists the
      // cellular interface (ccmni*/rmnet*) first, so when the laptop is
      // connected to this phone's hotspot the sweep would otherwise run
      // against the mobile subnet and never find the laptop.
      InternetAddress? fallback;

      for (final interface in interfaces) {
        final name = interface.name.toLowerCase();

        final isLocalNetwork = name.startsWith('wlan') ||
            name.startsWith('ap') ||
            name.startsWith('swlan') ||
            name.startsWith('eth');

        for (final address in interface.addresses) {
          if (address.isLoopback || address.type != InternetAddressType.IPv4) {
            continue;
          }

          if (isLocalNetwork) {
            return address.address;
          }

          fallback ??= address;
        }
      }

      return fallback?.address;
    } catch (e) {
      AppLog.e('ApiService', 'Could not read phone IP', error: e);
    }

    return null;
  }

  // ------------------------------------------------------------
  // CHECK POSSIBLE LAPTOP
  // ------------------------------------------------------------

  static Future<String?> _checkLaptop(
    String ip,
  ) async {
    // S9: HTTPS only; LaptopTrust accepts only the paired laptop.
    final base = 'https://$ip:${LaptopTrust.lanPort}';

    try {
      AppLog.d('ApiService', 'Checking $ip');

      // F9: the public health address. Only a J-Cloud laptop
      // answers 200 with service "j-cloud-laptop".
      final response = await _pooled
          .get(
            Uri.parse('$base/api/v1/health'),
          )
          .timeout(
            const Duration(seconds: 2),
          );

      AppLog.d('ApiService', '$ip responded with ${response.statusCode}');

      if (response.statusCode == 200 && _isLaptopHealth(response.body)) {
        AppLog.i('ApiService', 'Found server -> $base');

        return base;
      }

      // S9: no fallback for an older server.py. It has no HTTPS port,
      // so it never answers here; the user is asked to update it.
    } catch (_) {
      // Ignore devices that don't respond.
    }

    return null;
  }

  // F9: true when a health response came from a J-Cloud laptop.
  static bool _isLaptopHealth(String body) {
    try {
      final data = jsonDecode(body);

      return data is Map && data['service'] == 'j-cloud-laptop';
    } catch (_) {
      return false;
    }
  }

  // ------------------------------------------------------------
  // SERVER URL RESOLUTION
  // ------------------------------------------------------------

  static Future<bool> resolveActiveUrl() async {
    final override = resolveActiveUrlForTesting;
    if (override != null) return override();

    // Shared resolution lock: serialises concurrent callers so an older
    // asynchronous operation cannot overwrite a newer successful result.
    final inFlight = _resolveFlight;
    if (inFlight != null) {
      if (kDebugMode) {
        debugPrint(
          'MY CLOUD: Resolution already in flight; waiting for result.',
        );
      }
      return inFlight.future;
    }

    final flight = Completer<bool>();
    _resolveFlight = flight;

    try {
      final result = await _resolveActiveUrlUnlocked();
      flight.complete(result);
      return result;
    } catch (error, stackTrace) {
      flight.completeError(error, stackTrace);
      rethrow;
    } finally {
      if (identical(_resolveFlight, flight)) {
        _resolveFlight = null;
      }
    }
  }

  /// Real resolution body, extracted so resolveActiveUrl() can wrap it
  /// with the shared resolution lock without duplicating the finally
  /// observability block.
  static Future<bool> _resolveActiveUrlUnlocked() async {
    // F5: remember whether the phone was offline coming in, so a
    // successful resolve can tell every listening screen to refetch.
    final wasOffline = _connectionMode == 'offline';

    try {
      if (kDebugMode) {
        print('================================');
        print(
          'MY CLOUD CONNECTION CHECK',
        );

        print(
          'Local address: $_localAddress',
        );

        print(
          'Remote address: $_remoteAddress',
        );

        print(
          'Local token exists: '
          '${_localToken != null}',
        );

        print(
          'Online token exists: '
          '${_onlineToken != null}',
        );

        print(
          'Subscription: '
          '$_subscriptionPlan / '
          '$_subscriptionStatus',
        );
      }

      // ----------------------------------------------------------
      // 1. TRY SAVED LOCAL CONNECTION
      // ----------------------------------------------------------

      if (_localAddress != null && _localAddress!.isNotEmpty) {
        AppLog.d('ApiService', 'Checking LOCAL -> $_localAddress');

        var localWorks = await _checkHealth(
          _localAddress!,
        );

        if (!localWorks) {
          AppLog.w(
            'ApiService',
            'Local saved address failed once; retrying once.',
          );
          localWorks = await _checkHealth(_localAddress!);
        }

        if (localWorks) {
          _baseUrl = _localAddress!;

          // Automatically derive the Online Backend
          // from the laptop's current local address.

          _onlineBaseUrl = defaultOnlineBaseUrl;

          final prefs = await SharedPreferences.getInstance();

          // A staging build must not persist its define into the normal
          // address preference, so a later normal build is unaffected.
          if (!_stagingOnlineOverrideActive) {
            await prefs.setString(
              'online_backend_address',
              _onlineBaseUrl,
            );
          }

          _setConnectionMode('local');
          _markMethodConnected('local');

          // E: only now that LAN is established AND selected is the
          // relay proxy no longer needed, so tear it down last.
          try {
            await RelayService.shutdown();
          } catch (_) {}

          // F5: an offline phone just reconnected to the saved address.
          if (wasOffline) connectionRestored.value = true;

          // P0-2: the laptop answered, so any "reconnecting" has ended.
          reconnecting.value = false;

          AppLog.i('ApiService', 'Local connection succeeded.');

          AppLog.d('ApiService', 'Base URL -> $_baseUrl');

          AppLog.d('ApiService', 'Online Backend -> $_onlineBaseUrl');

          return true;
        }

        AppLog.w('ApiService', 'Local connection failed.');
      }

      final hasInterface =
          await ConnectivityService.instance.hasLocalNetworkInterface();
      // ----------------------------------------------------------
      // 2. TRY LAN DISCOVERY (only on a local network)
      // ----------------------------------------------------------

      // F5: a subnet sweep against mobile data or airplane mode can
      // never find the laptop and only burns seconds per retry tick.
      // Skip it whenever the phone has no usable local network
      // interface. A phone hosting a hotspot has `ap0` even when its
      // default internet transport is cellular, so this is independent
      // of ConnectivityService.onWifi; the remote branch below still
      // runs, exactly as before.
      if (!hasInterface) {
        AppLog.w('ApiService',
            'No local network interface; skipping LAN discovery.');
      } else {
        AppLog.d('ApiService', 'Trying LAN discovery…');

        final discoveredAddress = await discoverLaptop();

        if (discoveredAddress != null) {
          _localAddress = discoveredAddress;

          _baseUrl = discoveredAddress;

          // Automatically update Online Backend
          // using the laptop's discovered IP.
          _onlineBaseUrl = defaultOnlineBaseUrl;

          final prefs = await SharedPreferences.getInstance();

          // A staging build must not persist its define into the normal
          // address preference, so a later normal build is unaffected.
          if (!_stagingOnlineOverrideActive) {
            await prefs.setString(
              'online_backend_address',
              _onlineBaseUrl,
            );
          }

          _setConnectionMode('local');
          _markMethodConnected('local');

          await _saveLocalAddress(
            discoveredAddress,
          );

          // F5: an offline phone just found the laptop - tell the tabs.
          if (wasOffline) connectionRestored.value = true;

          // P0-2: the laptop answered, so any "reconnecting" has ended.
          reconnecting.value = false;

          AppLog.i('ApiService', 'Laptop found on LAN.');

          AppLog.d('ApiService', 'Base URL -> $_baseUrl');

          return true;
        }

        AppLog.w('ApiService', 'Laptop not found on LAN.');
      }

      // ----------------------------------------------------------
      // 3. REMOTE ACCESS
      // ----------------------------------------------------------

      // A signed-in account alone must not reach the laptop. Both remote
      // transports need this phone's laptop pairing; checking here (not in
      // the connection screen) also covers the retry timer and the resume
      // hook, which resolve without any UI in front of them.
      if (!_remoteTransportAllowed) {
        AppLog.i(
          'ApiService',
          'No paired laptop; staying offline instead of opening a remote '
          'transport.',
        );

        _setConnectionMode('offline');
        reconnecting.value = false;
        connectionRestored.value = false;

        return false;
      }

      // Refresh subscription BEFORE deciding on remote access.
      // The remote branch gates on the plan, so a stale cached plan
      // (e.g. the user upgraded on another device) would make the
      // wrong decision. The Online Backend is authoritative.
      await fetchSubscriptionStatus();

      if (_subscriptionPlan.toUpperCase() != 'PREMIUM') {
        AppLog.i(
          'ApiService',
          'Remote access unavailable. Premium subscription required.',
        );

        _setConnectionMode('offline');

        // F5: keep the restore flag false while the phone is offline.
        connectionRestored.value = false;

        return false;
      }

      AppLog.d('ApiService', 'Premium detected.');

      AppLog.d('ApiService', 'Trying remote laptop connection…');

      // Priority: relay first, then the laptop's Quick Tunnel. Each
      // candidate is probed before the next is considered, so a relay URL
      // that no longer answers falls through instead of stranding remote
      // access in "offline".
      final relayUrl = await _relayRemoteAddress();

      String? remoteUrl;

      if (relayUrl != null) {
        if (await _checkHealth(relayUrl)) {
          remoteUrl = relayUrl;
        } else {
          AppLog.w('ApiService', 'Relay did not answer; trying Quick Tunnel.');
        }
      } else {
        AppLog.d('ApiService', 'Relay unavailable; trying Quick Tunnel.');
      }

      // Switching transport while bytes are in flight is exactly what a
      // dropped transfer looks like, so the tunnel candidate is only tried
      // when nothing is moving.
      if (remoteUrl == null && !hasActiveLaptopTransfer) {
        final tunnelUrl = await _fetchTunnelAddress();

        if (tunnelUrl != null) {
          if (await _checkHealth(tunnelUrl)) {
            remoteUrl = tunnelUrl;
          } else {
            AppLog.w('ApiService', 'Quick Tunnel did not answer.');
          }
        }
      }

      if (remoteUrl != null) {
        _baseUrl = remoteUrl;
        _remoteAddress = remoteUrl;
        _setConnectionMode('remote');
        _markMethodConnected('remote');

        // Persist only a URL that just answered: a dead relay loopback
        // address must not become the next cold start's candidate.
        final prefs = await SharedPreferences.getInstance();

        await prefs.setString(
          'remote_address',
          remoteUrl,
        );

        // The tunnel won, so the relay proxy is no longer the chosen
        // transport. Close it AFTER the commit (as the LAN path does), and
        // only when no transfer is still using it.
        if (relayUrl != null &&
            remoteUrl != relayUrl &&
            !hasActiveLaptopTransfer) {
          try {
            await RelayService.shutdown();
          } catch (_) {}
        }

        // F5: an offline phone just reached the laptop remotely.
        if (wasOffline) connectionRestored.value = true;

        // P0-2: the laptop answered, so any "reconnecting" has ended.
        reconnecting.value = false;

        AppLog.i('ApiService', 'Remote connection succeeded.');

        AppLog.d('ApiService', 'Base URL -> $_baseUrl');

        return true;
      }

      // P0-2: a resolution that failed every probe while the laptop was
      // still sending bytes has not proved the laptop is gone. Bytes are
      // the stronger answer, so keep the working mode and address, report
      // "reconnecting", and let the verifier's next tick decide. Only a
      // genuinely silent laptop falls through to offline.
      if (shouldHoldOffOfflineVerdict) {
        reconnecting.value = true;

        AppLog.w(
          'ApiService',
          'Resolution found no answer, but the laptop sent a payload within '
          '${livenessEvidenceWindow.inSeconds}s; staying connected and '
          're-checking.',
        );

        return false;
      }

      _setConnectionMode('offline');
      reconnecting.value = false;

      // F5: nothing connected this time; down-grade the flag so the
      // next successful resolve notifies the listening tabs again.
      connectionRestored.value = false;

      if (kDebugMode) {
        print(
          'MY CLOUD: ❌ NO CONNECTION AVAILABLE',
        );

        print('================================');
      }

      return false;
    } finally {
      // Observability only: preserve every existing return and check.
      notificationConnectionChecks.value++;
    }
  }

// ------------------------------------------------------------
// MANUAL CONNECTION SELECTION IMPLEMENTATION
// ------------------------------------------------------------

  /// The user explicitly picked a connection method. Reuses the existing
// LAN / relay / tunnel paths rather than building parallel ones.
//
// Rules:
// - Only one attempt at a time (_switchInProgress).
// - If we are already connected via a working method, that connection
//   stays alive while the new attempt runs; on failure the old one is
//   untouched.
// - On success, _connectionMode and _baseUrl are updated exactly as
//   resolveActiveUrl() would, so every existing caller keeps working.
  static Future<void> selectConnectionMethod(ConnectionMethod method) async {
    print('SYNC DEBUG selectConnectionMethod: start, method=$method, _switchInProgress=$_switchInProgress');
    AppLog.d('ApiService', 'DEBUG selectConnectionMethod: start, method=$method, _switchInProgress=$_switchInProgress');
    if (_switchInProgress) {
      AppLog.d('ApiService', 'DEBUG selectConnectionMethod: early return due to _switchInProgress');
      return;
    }

    _switchInProgress = true;
    _selectedMethod = method;

    // F5: remember whether the phone was offline coming in, so a successful
    // manual connect can tell every listening screen to refetch. This must be
    // captured BEFORE the _try* helper below commits a new connection mode.
    final wasOffline = _connectionMode == 'offline';

    // Reset this method's state to connecting; clear any old failure.
    _clearManualFailure(method);
    _setMethodState(method, ManualConnectionStatus.connecting, null);

    bool success = false;
    String? failure;

    try {
      switch (method) {
        case ConnectionMethod.lan:
          AppLog.d('ApiService', 'DEBUG selectConnectionMethod: calling _tryLan');
          success = await _tryLan();
          break;
        case ConnectionMethod.relay:
          AppLog.d('ApiService', 'DEBUG selectConnectionMethod: calling _tryRelay');
          success = await _tryRelay();
          break;
        case ConnectionMethod.quickTunnel:
          AppLog.d('ApiService', 'DEBUG selectConnectionMethod: calling _tryQuickTunnel');
          success = await _tryQuickTunnel();
          break;
      }
    } catch (e) {
      failure = e.toString();
      AppLog.e('ApiService', 'Manual connection ($method) threw', error: e);
    }

    AppLog.d('ApiService', 'DEBUG selectConnectionMethod: success=$success, failure=$failure');
    if (!success) {
      _setMethodState(method, ManualConnectionStatus.failed, failure);
      // Only overwrite the method-specific failure if an exception was caught.
      // The _try* methods already set appropriate failure messages for
      // expected failures (e.g., "Pair your laptop first.").
      if (failure != null) {
        switch (method) {
          case ConnectionMethod.lan:
            _lanFailure = failure;
            break;
          case ConnectionMethod.relay:
            _relayFailure = failure;
            AppLog.d('ApiService', 'DEBUG selectConnectionMethod: set _relayFailure=$_relayFailure');
            break;
          case ConnectionMethod.quickTunnel:
            _quickTunnelFailure = failure;
            break;
        }
      }
    }

    _switchInProgress = false;

    // F5: a manual transport choice that just brought the phone back from
    // offline must refetch every listening screen, exactly as the resolver's
    // own success path does (see _resolveActiveUrlUnlocked). Without this the
    // HomeTab keeps its offline placeholders - red OFFLINE pill, "Cannot reach
    // your laptop", empty storage/recent rows - until the 45 s timer ticks,
    // even though the laptop is already answering on the new transport.
    //
    // One-shot, and it clears again on the next attempt that ends offline, so
    // it cannot make a screen claim data it never fetched. The false-then-true
    // dance guarantees a notification even if the flag was already true.
    if (success && wasOffline) {
      connectionRestored.value = false;
      connectionRestored.value = true;
    }

    AppLog.d('ApiService', 'DEBUG selectConnectionMethod: done, _switchInProgress=false');
  }

  /// LAN: health-check the saved address, then fall back to LAN discovery.
  ///
  /// A single failed health check is retried once: a transient hotspot
  /// hiccup must not cascade into abandoning a still-healthy LAN.
  static Future<bool> _tryLan() async {
    // Step 1: saved address health check (with one transient retry).
    if (_localAddress != null && _localAddress!.isNotEmpty) {
      AppLog.d('ApiService', 'Manual LAN: checking saved $_localAddress');
      var works = await _checkHealth(_localAddress!);
      if (!works) {
        AppLog.w(
          'ApiService',
          'Manual LAN: saved address failed once; retrying once.',
        );
        works = await _checkHealth(_localAddress!);
      }
      if (works) {
        _baseUrl = _localAddress!;
        _setConnectionMode('local');
        _markMethodConnected('local');
        await _saveLocalAddress(_localAddress!);
        AppLog.i('ApiService', 'Manual LAN via saved address.');
        return true;
      }
      AppLog.w('ApiService', 'Manual LAN: saved address failed.');
    }

    // Step 2: LAN discovery.
    AppLog.d('ApiService', 'Manual LAN: discovering…');
    final discovered = await discoverLaptop();
    if (discovered != null) {
      _localAddress = discovered;
      _baseUrl = discovered;
      _setConnectionMode('local');
      _markMethodConnected('local');
      await _saveLocalAddress(discovered);
      AppLog.i('ApiService', 'Manual LAN via discovery: $discovered');
      return true;
    }

    AppLog.w('ApiService', 'Manual LAN: no laptop found.');
    return false;
  }

  /// Relay: open a relay session and health-check the local proxy URL.
  static Future<bool> _tryRelay() async {
    AppLog.d('ApiService', 'DEBUG _tryRelay: _remoteTransportAllowed=$_remoteTransportAllowed, _localToken=$_localToken');
    if (!_remoteTransportAllowed) {
      AppLog.w('ApiService', 'Manual Relay: no paired laptop.');
      _relayFailure = 'Pair your laptop first.';
      AppLog.d('ApiService', 'DEBUG _tryRelay: set _relayFailure=$_relayFailure');
      return false;
    }

    final relayUrl = await RelayService.ensureRelayBaseUrl();
    if (relayUrl == null || relayUrl.isEmpty) {
      AppLog.w('ApiService', 'Manual Relay: no relay URL.');
      _relayFailure = 'No remote connection is ready yet. '
          'Check the laptop is on and online, then try again.';
      return false;
    }

    final works = await _checkHealth(relayUrl);
    if (works) {
      _remoteAddress = relayUrl;
      _baseUrl = relayUrl;
      _setConnectionMode('remote');
      _markMethodConnected('remote');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('remote_address', relayUrl);
      AppLog.i('ApiService', 'Manual Relay via $relayUrl');
      return true;
    }

    AppLog.w('ApiService', 'Manual Relay: health check failed.');
    _relayFailure = 'The primary remote did not answer. '
        'Check the laptop is on and online, then try again.';
    return false;
  }

  /// Quick Tunnel: ask the online backend for the tunnel URL, health-check it.
  ///
  /// Tunnel-only on purpose: this is the tile labelled "Quick Tunnel", so it
  /// must not silently connect through the relay (the automatic path already
  /// tries the relay first and falls back here).
  static Future<bool> _tryQuickTunnel() async {
    if (!_remoteTransportAllowed) {
      AppLog.w('ApiService', 'Manual Quick Tunnel: no paired laptop.');
      _quickTunnelFailure = 'Pair your laptop first.';
      return false;
    }

    final tunnelUrl = await _fetchTunnelAddress();
    if (tunnelUrl == null || tunnelUrl.isEmpty) {
      AppLog.w('ApiService', 'Manual Quick Tunnel: no tunnel URL.');
      _quickTunnelFailure = 'The laptop has no secondary remote address yet. '
          'Turn on remote access in the laptop app, then try again.';
      return false;
    }

    final works = await _checkHealth(tunnelUrl);
    if (works) {
      _remoteAddress = tunnelUrl;
      _baseUrl = tunnelUrl;
      _setConnectionMode('remote');
      _markMethodConnected('remote');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('remote_address', tunnelUrl);
      AppLog.i('ApiService', 'Manual Quick Tunnel via $tunnelUrl');
      return true;
    }

    AppLog.w('ApiService', 'Manual Quick Tunnel: health check failed.');
    _quickTunnelFailure = 'The secondary remote did not answer. '
        'Check the laptop is on and online, then try again.';
    return false;
  }

  static void _setMethodState(
    ConnectionMethod method,
    ManualConnectionStatus status, [
    String? detail,
  ]) {
    final notifier = _notifierFor(method);
    notifier.value = ManualConnectionState(
      method: method,
      status: status,
      detail: detail,
    );
  }

  static void _clearManualFailure(ConnectionMethod method) {
    switch (method) {
      case ConnectionMethod.lan:
        _lanFailure = null;
        break;
      case ConnectionMethod.relay:
        _relayFailure = null;
        break;
      case ConnectionMethod.quickTunnel:
        _quickTunnelFailure = null;
        break;
    }
  }

  static ValueNotifier<ManualConnectionState> _notifierFor(
    ConnectionMethod method,
  ) {
    switch (method) {
      case ConnectionMethod.lan:
        return manualLanState;
      case ConnectionMethod.relay:
        return manualRelayState;
      case ConnectionMethod.quickTunnel:
        return manualQuickTunnelState;
    }
  }

  /// Called by resolveActiveUrl() on success so the UI tiles reflect the
// method that actually connected (even when the user did not pick it).
  static void _markMethodConnected(String mode) {
    final method = mode == 'local'
        ? ConnectionMethod.lan
        : (_baseUrl.startsWith('https://')
            ? ConnectionMethod.quickTunnel
            : ConnectionMethod.relay);
    _setMethodState(method, ManualConnectionStatus.connected, null);
    // Other methods go back to available so only the active tile shows connected.
    for (final m in ConnectionMethod.values) {
      if (m != method) {
        _setMethodState(m, ManualConnectionStatus.available, null);
      }
    }
    // A transport switch can keep the mode at 'remote' while the base URL
    // changes; the mode setter would not fire, so notify the listeners here.
    connectionStateChanges.value++;
  }

// ------------------------------------------------------------
// HEALTH CHECK
// ------------------------------------------------------------

  static Future<bool> _checkHealth(
    String url, {
    Duration timeout = _idleProbeTimeout,
  }) async {
    try {
      // F9: public health address; no session needed.
      final healthUrl = '$url/api/v1/health';

      if (kDebugMode) {
        print('================================');
        print(
          'MY CLOUD HEALTH CHECK',
        );

        print(
          'URL: $healthUrl',
        );
      }

      final stopwatch = Stopwatch()..start();

      final res = await _pooled
          .get(
            Uri.parse(healthUrl),
          )
          .timeout(
            // F5: a health probe that cannot answer within ~3 s is not
            // connected; lingering up to 10 s only delayed offline UI.
            // P0-2: the caller may widen this while a transfer is
            // running - see healthProbeTimeout.
            timeout,
          );

      stopwatch.stop();

      if (kDebugMode) {
        print(
          'Response received in: '
          '${stopwatch.elapsedMilliseconds} ms',
        );

        print(
          'Status: ${res.statusCode}',
        );

        print(
          'Body: ${res.body}',
        );

        print('================================');
      }

      if (res.statusCode == 200) {
        final healthy = _isLaptopHealth(res.body);
        if (healthy) noteLaptopPayload();
        return healthy;
      }

      // Older server.py without the health address: use the
      // previous check.
      // D04: a 401 still means the laptop answered - this phone is
      // simply not paired (or its session ended). Reachability and
      // pairing are separate questions; hasValidLocalSession()
      // answers the second. This matches _checkLaptop().
      if (res.statusCode == 404) {
        final legacy = await _pooled
            .get(
              Uri.parse('$url/api/v1/system/info'),
              headers: _authHeaders(),
            )
            .timeout(
              const Duration(seconds: 3),
            );

        final answered =
            legacy.statusCode == 200 || legacy.statusCode == 401;
        // A 401 is the laptop answering, which is the only thing this
        // probe is asking. Pairing is a separate question.
        if (answered) noteLaptopPayload();
        return answered;
      }

      return false;
    } on SocketException catch (e) {
      if (kDebugMode) {
        print(
          '❌ SocketException',
        );

        print(
          'Message: $e',
        );
      }

      return false;
    } on TimeoutException catch (e) {
      if (kDebugMode) {
        print(
          '❌ TIMEOUT',
        );

        print(
          'Message: $e',
        );
      }

      return false;
    } on HttpException catch (e) {
      if (kDebugMode) {
        print(
          '❌ HttpException',
        );

        print(
          'Message: $e',
        );
      }

      return false;
    } on FormatException catch (e) {
      if (kDebugMode) {
        print(
          '❌ Invalid URL',
        );

        print(
          'Message: $e',
        );
      }

      return false;
    } catch (e) {
      if (kDebugMode) {
        print(
          '❌ Unknown health-check error',
        );

        print(
          'Type: ${e.runtimeType}',
        );

        print(
          'Message: $e',
        );
      }

      return false;
    }
  }

  // ------------------------------------------------------------
  // ADDRESS SETTINGS
  // ------------------------------------------------------------

  static Future<void> setLocalAddress(
    String address,
  ) async {
    _localAddress = _formatUrl(address);

    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(
      _savedLocalAddressKey,
      _localAddress!,
    );
  }

  static Future<void> setRemoteAddress(
    String address,
  ) async {
    _remoteAddress = _formatUrl(address);

    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(
      'remote_address',
      _remoteAddress!,
    );
  }

  static Future<void> setOnlineBackendAddress(
    String address,
  ) async {
    _onlineBaseUrl = _formatUrl(address);

    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(
      'online_backend_address',
      _onlineBaseUrl,
    );
  }

  static String _formatUrl(
    String input,
  ) {
    var url = input.trim();

    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'http://$url';
    }

    if (url.endsWith('/')) {
      url = url.substring(
        0,
        url.length - 1,
      );
    }

    return url;
  }

  // ------------------------------------------------------------
  // LOCAL LAPTOP SERVER HEADERS
  // ------------------------------------------------------------

  /// One shared HTTP client (Phase 1 / F1): see lib/services/http_pool.dart.
  /// Carries no default headers and no identity of its own - authorization
  /// stays per-request, and idle sockets are keyed per host:port origin,
  /// so nothing here changes which token reaches which server.
  static http.Client get _pooled => _TunnelE2eClient(HttpPool.client);

  static void _clearImageCache() {
    try {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    } catch (_) {
      // Background isolates have no PaintingBinding; never fail
      // credential teardown over image-cache housekeeping.
    }
  }

  static Map<String, String> _authHeaders() {
    final headers = <String, String>{
      'Content-Type': 'application/json',
    };

    if (_localToken != null && _localToken!.isNotEmpty) {
      headers['Authorization'] = 'Bearer $_localToken';
    }

    return headers;
  }

  /// Extracts a safe, user-facing message from a JSON error body.
  ///
  /// Uses the server's "detail" only when it is a plain sentence;
  /// anything unexpected falls back to [fallback]. Never surfaces raw
  /// exception text or internals.
  /// S6. The laptop's note on a successful upload, or null when the
  /// reply carries only the normal success text (or is unreadable).
  static String? _uploadNotice(String body) {
    try {
      final decoded = jsonDecode(body);

      if (decoded is Map<String, dynamic> && decoded['limit_reached'] == true) {
        final message = decoded['message'];
        if (message is String && message.trim().isNotEmpty) {
          return message.trim();
        }
        return "You've now reached today's upload limit.";
      }
    } catch (_) {
      // Not JSON, or not the shape we expect: no note.
    }

    return null;
  }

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
      }
    } catch (_) {
      // Body was not JSON, or not the shape we expect.
    }

    return fallback;
  }

  // ------------------------------------------------------------
  // FAILURE CLASSIFICATION (D06)
  // ------------------------------------------------------------
  //
  // Every read method routes its failures through these two helpers,
  // so the same condition always produces the same reason and the same
  // wording. Nothing here changes what is sent on the wire.

  static ApiFailure _failureFromResponse(
    http.Response res, {
    ApiScope scope = ApiScope.laptop,
  }) {
    final kind = failureKindForStatus(res.statusCode);

    return ApiFailure(
      kind: kind,
      message: _safeDetail(
        res.body,
        fallback: defaultMessageFor(kind, scope: scope),
      ),
      scope: scope,
      statusCode: res.statusCode,
      code: _errorCode(res),
    );
  }

  // D05: the laptop's stable error code, from the reply body or,
  // for HEAD replies with no body, the X-JCloud-Error header.
  // Null when the server sent none.
  static String? _errorCode(http.BaseResponse res) {
    final header = res.headers['x-jcloud-error'];

    if (header != null && header.isNotEmpty) {
      return header;
    }

    if (res is http.Response && res.body.isNotEmpty) {
      try {
        final data = jsonDecode(res.body);

        if (data is Map && data['code'] is String) {
          return data['code'] as String;
        }
      } catch (_) {
        // Not JSON: no code.
      }
    }

    return null;
  }

  static ApiFailure _failureFromException(
    Object e, {
    ApiScope scope = ApiScope.laptop,
  }) {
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
      message: defaultMessageFor(kind, scope: scope),
      scope: scope,
      cause: e,
    );
  }

  // ------------------------------------------------------------
  // UNAUTHORIZED
  // ------------------------------------------------------------

  /// Try to renew the local session after a 401.
  ///
  /// Failure classification (PRIORITY 1 / D3):
  /// - Temporary failure (network, 503, 429, 5xx): preserve the local token,
  ///   do not delete secure storage, do not clear the image cache, do not
  ///   fire onUnauthorized. Return false so the caller can report a
  ///   try-again-later failure. A later request may attempt renewal again.
  /// - Permanent failure (401 after phone refresh, 403 revocation, 404
  ///   wrong account / no device identity): clear credentials per existing
  ///   security rules and fire onUnauthorized.
  ///
  /// Returns true if renewal succeeded and the caller should retry the request.
  /// Returns false if renewal failed.
  static Future<bool> _handleUnauthorized() async {
    final result = await renewLocalSession();

    if (result.success) {
      _lastLocalRenewalFailureKind = null;
      AppLog.i(
          'ApiService', 'Local session renewed after 401; not clearing token.');
      return true;
    }

    switch (result.kind) {
      case RenewalFailureKind.temporary:
        // Preserve everything: token, secure storage, image cache.
        // Do not fire onUnauthorized. The caller reports a temporary failure.
        _lastLocalRenewalFailureKind = RenewalFailureKind.temporary;
        AppLog.w(
          'ApiService',
          'Local renewal temporarily failed (status ${result.statusCode}); '
              'preserving local token and secure storage.',
        );
        return false;

      case RenewalFailureKind.permanent:
        // Confirmed authorization failure: clear credentials per security rules.
        _lastLocalRenewalFailureKind = RenewalFailureKind.permanent;
        _localToken = null;

        await _deleteSecure(_secureLocalToken);

        // The laptop token is gone; forget previews cached under it (8.4).
        _clearImageCache();
        if (onUnauthorized != null) {
          onUnauthorized!();
        }
        return false;
    }
  }

  // ------------------------------------------------------------
  // FORCED SIGN-OUT (D07b)
  // ------------------------------------------------------------
  //
  // The online service refused the refresh token (reuse detected,
  // revoked, invalid or expired). Treat it as a possible account
  // compromise: clear every saved sign-in, including the laptop
  // session, then let main.dart open login.

  static Future<void> _forceSignOut() async {
    if (_signingOut) return;

    _signingOut = true;

    try {
      await clearSession();

      _localToken = null;

      await _deleteSecure(_secureLocalToken);

      _setOnlineCheck('signed_out');

      AppLog.w('ApiService', 'Signed out: online sign-in was revoked.');

      if (onSignedOut != null) {
        onSignedOut!();
      }
    } finally {
      _signingOut = false;
    }
  }
  // ------------------------------------------------------------
  // CLEAR PHONE ACCOUNT SESSION
  // ------------------------------------------------------------
  //
  // Ends the phone ACCOUNT session only.
  //
  // The laptop local session (_localToken) is a separate
  // security boundary and is deliberately left intact, so
  // logging out of the account does not unpair the laptop.
  //
  // Runtime fields and SharedPreferences are cleared together
  // so the two can never diverge.

  // Optional B1 persisted suppression; never changes laptop pairing authority.
  static Future<void> Function()? beforeNotificationSessionClear;

  static Future<void> clearSession() async {
    _onlineToken = null;
    _phoneRefreshToken = null;
    _cachedAccountId = null;

    _subscriptionPlan = 'Locked';
    _subscriptionStatus = 'inactive';
    _subscriptionIsTrial = false;
    _subscriptionTrialExpiresAt = null;
    _subscriptionTrialDaysRemaining = null;
    _subscriptionTrialEligible = false;
    _subscriptionCanBuyPremium = true;

    _remoteAddress = null;
    _setConnectionMode('offline');

    // The plan cache belongs to the session that produced it.
    _subscriptionLastData = null;
    _subscriptionFetchedAt = null;
    connectionRestored.value = false;

    // Phase 1: no pooled socket may outlive the session it was
    // opened under, and no preview image fetched under it should
    // either (PERFORMANCE_REVIEW 8.4 / 8.5.5).
    HttpPool.invalidate();
    _clearImageCache();
    // R-15: drop any open relay tunnel on sign-out.
    try {
      await RelayService.shutdown();
    } catch (_) {}
    // Invalidate queued alerts before awaiting credential cleanup.
    notificationSessionChanges.value++;
    try {
      await beforeNotificationSessionClear?.call();
    } catch (_) {
      // Keep existing sign-out cleanup running; unreadable push state fails closed.
    }

    final prefs = await SharedPreferences.getInstance();

    await _deleteSecure(_secureOnlineToken);
    await _deleteSecure(_secureRefreshToken);
    await prefs.remove('subscription_plan');
    await prefs.remove('subscription_status');
    await prefs.remove('subscription_is_trial');
    await prefs.remove('subscription_trial_expires_at');
    await prefs.remove('subscription_trial_days_remaining');
    await prefs.remove('remote_address');

    AppLog.i('ApiService', 'Phone account session cleared.');
  }

  // ------------------------------------------------------------
  // ONLINE LOGIN
  // ------------------------------------------------------------

  static Future<Map<String, dynamic>?> login(
    String email,
    String password,
  ) async {
    try {
      final res = await _pooled
          .post(
            Uri.parse(
              '$_onlineBaseUrl/api/v1/auth/login',
            ),
            headers: {
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'email': email,
              'password': password,
            }),
          )
          .timeout(const Duration(seconds: 15));

      if (kDebugMode) {
        print(
          'LOGIN STATUS: ${res.statusCode}',
        );

        print(
          'LOGIN RESPONSE: ${res.body}',
        );
      }

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);

        _onlineToken = data['access_token'] ?? data['token'];
        _phoneRefreshToken =
            data['phone_refresh_token'] ?? data['refresh_token'];

        if (_onlineToken != null) {
          await _writeSecure(_secureOnlineToken, _onlineToken!);

          if (_phoneRefreshToken != null && _phoneRefreshToken!.isNotEmpty) {
            await _writeSecure(_secureRefreshToken, _phoneRefreshToken!);
          }
        }

        if (data is Map) {
          await _bindSignedInAccount(Map<String, dynamic>.from(data));
        }

        return {
          'token': _onlineToken,
        };
      }
    } catch (e) {
      if (kDebugMode) {
        print(
          'ApiService: Login error -> $e',
        );
      }
    }

    return null;
  }

  // ------------------------------------------------------------
  // TYPED SIGN-IN (D06, Batch 4b)
  // ------------------------------------------------------------
  //
  // Same requests and the same token storage as login() and
  // register() above, which stay unchanged for any older caller.
  // These add the reason a sign-in failed, so a screen can say
  // "wrong password" or "no internet" instead of guessing.
  // Response bodies are never logged: they carry tokens.

  static Future<ApiResult<Map<String, dynamic>>> loginResult(
    String email,
    String password,
  ) {
    return _authRequest(
      path: '/api/v1/auth/login',
      body: {
        'email': email,
        'password': password,
      },
      registering: false,
    );
  }

  /// Requests a password-reset code for [email].
  ///
  /// The online backend answers one constant body whether or not an
  /// account owns the address, so a success here says only that the
  /// request was accepted - never that the email exists.
  ///
  /// STAGE6 Option A′: when this phone still holds the account's live
  /// session and a confirmed push registration, the proof it already
  /// persists is attached, and the server then answers with the code in
  /// [PasswordResetResult.resetCode] instead of leaving it to the
  /// mailbox. Nothing is claimed otherwise: a signed-out phone sends
  /// exactly the unauthenticated request the endpoint was built for.
  static Future<PasswordResetResult> requestPasswordResetResult(
    String email,
  ) async {
    final proof = await _readResetPhoneProof();

    return _passwordResetPost(
      path: '/api/v1/auth/password-reset/request',
      body: {
        'email': email,
        ...?proof?.toBodyFields(),
      },
      extraHeaders: proof?.toHeaders(),
    );
  }

  /// Reads the proof out of the keystore, or null when this phone has
  /// nothing to prove with.
  ///
  /// A plain read: no token is minted here, and nothing is written. The
  /// values come back exactly as the enrollment and sign-in paths left
  /// them, trimmed only of whitespace.
  static Future<ResetPhoneProof?> _readResetPhoneProof() async {
    final registrationJson = await _secureStorage.read(
      key: pushRegistrationStorageKey,
    );
    final accessToken = await _secureStorage.read(
      key: _secureOnlineToken,
    );
    final refreshToken = await _secureStorage.read(
      key: _secureRefreshToken,
    );

    return buildResetPhoneProof(
      registrationJson: registrationJson,
      accessToken: accessToken,
      refreshToken: refreshToken,
    );
  }

  /// Exchanges [code] for [newPassword].
  ///
  /// The backend applies registration's own 8-character floor and
  /// nothing stronger, so this screen validates the same rule the
  /// sign-up screen does rather than inventing a stricter one.
  static Future<PasswordResetResult> confirmPasswordResetResult({
    required String email,
    required String code,
    required String newPassword,
  }) async {
    return _passwordResetPost(
      path: '/api/v1/auth/password-reset/confirm',
      body: {
        'email': email,
        'code': code,
        'new_password': newPassword,
      },
    );
  }

  /// One POST shared by the two reset endpoints.
  ///
  /// Neither endpoint issues a token, so neither goes through
  /// [_authRequest]: a reset call must never write a session. The
  /// server's own `detail` / `message` string is shown when it sends
  /// one, which is what makes "invalid or expired" recoverable
  /// instead of a dead end, and every failure keeps its [FailureKind]
  /// so the caller never has to look at a status code.
  /// [extraHeaders] carries the optional proof bearer the reset
  /// request may attach; the confirm endpoint sends none.
  static Future<PasswordResetResult> _passwordResetPost({
    required String path,
    required Map<String, String> body,
    Map<String, String>? extraHeaders,
  }) async {
    try {
      final res = await _pooled
          .post(
            Uri.parse('$_onlineBaseUrl$path'),
            headers: <String, String>{
              'Content-Type': 'application/json',
              ...?extraHeaders,
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 20));

      Map<String, dynamic>? data;

      try {
        final decoded = jsonDecode(res.body);

        if (decoded is Map) {
          data = decoded.cast<String, dynamic>();
        }
      } catch (_) {
        data = null;
      }

      final detail = data?['detail']?.toString();
      final serverMessage = data?['message']?.toString();
      final resetCode = data?['reset_code']?.toString();
      final message = (detail != null && detail.isNotEmpty)
          ? detail
          : (serverMessage != null && serverMessage.isNotEmpty
              ? serverMessage
              : 'Something went wrong. Please try again.');

      if (res.statusCode == 200 ||
          res.statusCode == 201 ||
          res.statusCode == 202) {
        // Only the request endpoint ever returns a code, and only for a
        // caller that proved the account. A blank value is the same as
        // no value: the email is the only source then.
        final code = (resetCode != null && resetCode.isNotEmpty)
            ? resetCode
            : null;

        return PasswordResetResult(
          success: true,
          message: message,
          resetCode: code,
        );
      }

      // 429 carries no body worth parsing: the reset limiter fired.
      if (res.statusCode == 429) {
        return PasswordResetResult(
          success: false,
          failureKind: FailureKind.unavailable,
          message: 'Too many attempts. Try again in a few minutes.',
        );
      }

      return PasswordResetResult(
        success: false,
        failureKind: FailureKind.unknown,
        message: message,
      );
    } catch (e) {
      AppLog.w('ApiService', 'Password reset call failed ($path): $e');

      return PasswordResetResult(
        success: false,
        failureKind: FailureKind.unreachable,
        message: defaultMessageFor(
          FailureKind.unreachable,
          scope: ApiScope.online,
        ),
      );
    }
  }

  static Future<ApiResult<Map<String, dynamic>>> registerResult(
    String email,
    String username,
    String password,
  ) {
    return _authRequest(
      path: '/api/v1/auth/register',
      body: {
        'email': email,
        'username': username,
        'password': password,
      },
      registering: true,
    );
  }

  static Future<Map<String, dynamic>?> register(
    String email,
    String username,
    String password,
  ) async {
    try {
      final res = await _pooled
          .post(
            Uri.parse(
              '$_onlineBaseUrl/api/v1/auth/register',
            ),
            headers: {
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'email': email,
              'username': username,
              'password': password,
            }),
          )
          .timeout(const Duration(seconds: 15));

      if (kDebugMode) {
        print(
          'REGISTER STATUS: ${res.statusCode}',
        );

        print(
          'REGISTER RESPONSE: ${res.body}',
        );
      }

      if (res.statusCode == 200 || res.statusCode == 201) {
        final data = jsonDecode(res.body);

        _onlineToken = data['access_token'] ?? data['token'];

        _phoneRefreshToken =
            data['phone_refresh_token'] ?? data['refresh_token'];

        if (_onlineToken != null) {
          await _writeSecure(_secureOnlineToken, _onlineToken!);

          if (_phoneRefreshToken != null && _phoneRefreshToken!.isNotEmpty) {
            await _writeSecure(_secureRefreshToken, _phoneRefreshToken!);
          }
        }

        if (data is Map) {
          await _bindSignedInAccount(Map<String, dynamic>.from(data));
        }

        return data;
      }

      return null;
    } catch (e) {
      if (kDebugMode) {
        print(
          'ApiService: Register error -> $e',
        );
      }

      return null;
    }
  }

  static Future<ApiResult<Map<String, dynamic>>> _authRequest({
    required String path,
    required Map<String, String> body,
    required bool registering,
  }) async {
    try {
      final res = await _pooled
          .post(
            Uri.parse('$_onlineBaseUrl$path'),
            headers: {
              'Content-Type': 'application/json',
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 20));

      if (res.statusCode == 200 || res.statusCode == 201) {
        final data = jsonDecode(res.body);
        final token =
            data is Map ? (data['access_token'] ?? data['token']) : null;

        if (token == null || token.toString().isEmpty) {
          AppLog.w('ApiService', 'Sign-in response had no token ($path)');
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

        final refresh = data['phone_refresh_token'] ?? data['refresh_token'];

        _onlineToken = token.toString();
        _phoneRefreshToken = refresh?.toString();

        await _writeSecure(_secureOnlineToken, _onlineToken!);

        if (_phoneRefreshToken != null && _phoneRefreshToken!.isNotEmpty) {
          await _writeSecure(_secureRefreshToken, _phoneRefreshToken!);
        }

        if (data is Map) {
          await _bindSignedInAccount(Map<String, dynamic>.from(data));
        }

        return ApiResult<Map<String, dynamic>>.success({
          'token': _onlineToken,
        });
      }

      AppLog.w('ApiService', 'Sign-in refused ($path): ${res.statusCode}');
      return ApiResult<Map<String, dynamic>>.failure(
        _authFailure(res, registering: registering),
      );
    } catch (e) {
      AppLog.w('ApiService', 'Sign-in error ($path): $e');
      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromException(e, scope: ApiScope.online),
      );
    }
  }

  // ------------------------------------------------------------
  // F7. SIGN IN WITH GOOGLE
  // ------------------------------------------------------------
  //
  // The phone sends Google's ID token. The online server checks it with
  // Google and answers with the same two J-Cloud tokens as email login,
  // stored exactly the same way. ID tokens and response bodies are never
  // logged.

  /// Sign in, or create an account, with Google. Fails with code
  /// 'google_link_required' when the email already has a J-Cloud
  /// account: that account's password is then needed once
  /// (linkGoogleResult).
  static Future<ApiResult<Map<String, dynamic>>> googleSignInResult(
    String idToken,
  ) {
    return _googleAuthRequest(
      '/api/v1/auth/google',
      {'id_token': idToken},
    );
  }

  /// Links Google to an existing J-Cloud account, proven by its password.
  static Future<ApiResult<Map<String, dynamic>>> linkGoogleResult(
    String idToken,
    String password,
  ) {
    return _googleAuthRequest(
      '/api/v1/auth/google/link',
      {'id_token': idToken, 'password': password},
    );
  }

  static Future<ApiResult<Map<String, dynamic>>> _googleAuthRequest(
    String path,
    Map<String, String> body,
  ) async {
    try {
      final res = await _pooled
          .post(
            Uri.parse('$_onlineBaseUrl$path'),
            headers: {
              'Content-Type': 'application/json',
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 20));

      if (res.statusCode == 200 || res.statusCode == 201) {
        final data = jsonDecode(res.body);
        final token =
            data is Map ? (data['access_token'] ?? data['token']) : null;

        if (token == null || token.toString().isEmpty) {
          AppLog.w(
              'ApiService', 'Google sign-in response had no token ($path)');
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

        final refresh = data['phone_refresh_token'] ?? data['refresh_token'];

        _onlineToken = token.toString();
        _phoneRefreshToken = refresh?.toString();

        await _writeSecure(_secureOnlineToken, _onlineToken!);

        if (_phoneRefreshToken != null && _phoneRefreshToken!.isNotEmpty) {
          await _writeSecure(_secureRefreshToken, _phoneRefreshToken!);
        }

        if (data is Map) {
          await _bindSignedInAccount(Map<String, dynamic>.from(data));
        }

        return ApiResult<Map<String, dynamic>>.success({
          'token': _onlineToken,
          'created': data['created'] == true,
          'linked': data['linked'] == true,
        });
      }

      AppLog.w(
          'ApiService', 'Google sign-in refused ($path): ${res.statusCode}');
      return ApiResult<Map<String, dynamic>>.failure(_googleFailure(res));
    } catch (e) {
      AppLog.w('ApiService', 'Google sign-in error ($path): $e');
      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromException(e, scope: ApiScope.online),
      );
    }
  }

  /// F7. Whether the signed-in account has a password and a linked
  /// Google account. Null when it could not be read.
  static Future<Map<String, bool>?> fetchAuthMethods() async {
    final res = await _onlineGet('/api/v1/auth/methods');

    if (res == null || res.statusCode != 200) return null;

    try {
      final data = jsonDecode(res.body);
      if (data is Map) {
        return {
          'has_password': data['has_password'] == true,
          'google_linked': data['google_linked'] == true,
        };
      }
    } catch (_) {
      // Unreadable answer: treated as unknown.
    }
    return null;
  }

  /// F7. Adds a password to a Google-only account. [idToken] must come
  /// from a Google sign-in made just now: the server refuses one older
  /// than five minutes, judged by Google's own signed issue time.
  static Future<ApiResult<bool>> setPasswordResult(
    String idToken,
    String newPassword,
  ) async {
    if (_onlineToken == null || _onlineToken!.isEmpty) {
      return ApiResult<bool>.failure(
        ApiFailure(
          kind: FailureKind.unavailable,
          message: 'Sign in to My Cloud first.',
          scope: ApiScope.online,
          code: 'not_signed_in',
        ),
      );
    }

    Future<http.Response> send() => _pooled
        .post(
          Uri.parse('$_onlineBaseUrl/api/v1/auth/set-password'),
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer $_onlineToken',
          },
          body: jsonEncode({
            'id_token': idToken,
            'new_password': newPassword,
          }),
        )
        .timeout(const Duration(seconds: 20));

    final requestStartedAt = DateTime.now().millisecondsSinceEpoch;
    if (kDebugMode) {
      AppLog.d('ApiService',
          'set_password_request_started request_started_at_ms=$requestStartedAt');
    }

    try {
      var res = await send();

      // A plain 401 (no F7 code) means the J-Cloud access token expired:
      // refresh once and retry. A coded 401 (e.g. google_reauth_required)
      // is not something a token refresh can fix.
      if (res.statusCode == 401 && _googleDetail(res.body)['code'] == null) {
        if (await refreshPhoneAccessToken()) {
          res = await send();
          // Check for revocation if retry still returns 401 or 403
          if (res.statusCode == 401 || res.statusCode == 403) {
            await checkRevocationOnAuthFailure(res.statusCode);
          }
        }
      } else if (res.statusCode == 403) {
        // Check for revocation on 403 without prior 401
        await checkRevocationOnAuthFailure(403);
      }

      final requestFinishedAt = DateTime.now().millisecondsSinceEpoch;
      final elapsedMs = requestFinishedAt - requestStartedAt;
      final detail = _googleDetail(res.body);
      final backendCode = detail['code'];

      if (kDebugMode) {
        AppLog.d(
          'ApiService',
          'set_password_request_finished status=${res.statusCode} '
              'backend_code=${backendCode ?? 'none'} elapsed_ms=$elapsedMs',
        );
      }

      if (res.statusCode == 200) {
        return ApiResult<bool>.success(true);
      }

      AppLog.w('ApiService', 'Set password refused: ${res.statusCode}');
      return ApiResult<bool>.failure(_googleFailure(res));
    } catch (e) {
      final requestFinishedAt = DateTime.now().millisecondsSinceEpoch;
      final elapsedMs = requestFinishedAt - requestStartedAt;
      if (kDebugMode) {
        AppLog.d(
          'ApiService',
          'set_password_request_finished status=exception '
              'backend_code=none elapsed_ms=$elapsedMs',
        );
      }
      AppLog.w('ApiService', 'Set password error: $e');
      return ApiResult<bool>.failure(
        _failureFromException(e, scope: ApiScope.online),
      );
    }
  }

  /// STAGE6 Option D. Changes the signed-in account's password. The
  /// stored phone refresh token is sent as keep_refresh_token, so the
  /// server's revoke-others step leaves THIS phone's session alive.
  static Future<ApiResult<bool>> changePasswordResult(
    String currentPassword,
    String newPassword,
  ) async {
    if (_onlineToken == null || _onlineToken!.isEmpty) {
      return ApiResult<bool>.failure(
        ApiFailure(
          kind: FailureKind.unavailable,
          message: 'Sign in to My Cloud first.',
          scope: ApiScope.online,
          code: 'not_signed_in',
        ),
      );
    }

    final keepRefreshToken =
        (_phoneRefreshToken != null && _phoneRefreshToken!.isNotEmpty)
            ? _phoneRefreshToken
            : null;

    Future<http.Response> send() => _pooled
        .post(
          Uri.parse('$_onlineBaseUrl/api/v1/auth/change-password'),
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer $_onlineToken',
          },
          body: jsonEncode({
            'current_password': currentPassword,
            'new_password': newPassword,
            if (keepRefreshToken != null)
              'keep_refresh_token': keepRefreshToken,
          }),
        )
        .timeout(const Duration(seconds: 20));

    final requestStartedAt = DateTime.now().millisecondsSinceEpoch;
    if (kDebugMode) {
      AppLog.d('ApiService',
          'change_password_request_started request_started_at_ms=$requestStartedAt');
    }

    try {
      var res = await send();

      // A plain 401 (no code in the detail) means either the access token
      // expired or the current password is wrong; refresh once and retry
      // so the first case still works. A coded answer (409 parallel
      // change, 429 limiter) is never retried.
      if (res.statusCode == 401 && _googleDetail(res.body)['code'] == null) {
        if (await refreshPhoneAccessToken()) {
          res = await send();
          // Check for revocation if retry still returns 401 or 403
          if (res.statusCode == 401 || res.statusCode == 403) {
            await checkRevocationOnAuthFailure(res.statusCode);
          }
        }
      } else if (res.statusCode == 403) {
        // Check for revocation on 403 without prior 401
        await checkRevocationOnAuthFailure(403);
      }

      final requestFinishedAt = DateTime.now().millisecondsSinceEpoch;
      final elapsedMs = requestFinishedAt - requestStartedAt;
      if (kDebugMode) {
        AppLog.d(
          'ApiService',
          'change_password_request_finished status=${res.statusCode} '
              'elapsed_ms=$elapsedMs',
        );
      }

      if (res.statusCode == 200) {
        return ApiResult<bool>.success(true);
      }

      AppLog.w('ApiService', 'Change password refused: ${res.statusCode}');
      return ApiResult<bool>.failure(_changePasswordFailure(res));
    } catch (e) {
      final requestFinishedAt = DateTime.now().millisecondsSinceEpoch;
      final elapsedMs = requestFinishedAt - requestStartedAt;
      if (kDebugMode) {
        AppLog.d(
          'ApiService',
          'change_password_request_finished status=exception '
              'elapsed_ms=$elapsedMs',
        );
      }
      AppLog.w('ApiService', 'Change password error: $e');
      return ApiResult<bool>.failure(
        _failureFromException(e, scope: ApiScope.online),
      );
    }
  }

  /// The change-password endpoint answers a wrong current password as a
  /// plain 401 (the login failure's generic shape) and a too-short or
  /// too-long new password as a plain 400 string; only the parallel-
  /// change 409 and the 429 limiter carry a coded detail.
  static ApiFailure _changePasswordFailure(http.Response res) {
    final status = res.statusCode;

    if (status == 429) {
      return _googleFailure(res);
    }

    final detail = _googleDetail(res.body);
    final code = detail['code'];

    if (status == 409 && code == 'password_changed_in_parallel') {
      return ApiFailure(
        kind: FailureKind.conflict,
        message: detail['message'] ??
            'The password was changed in another session. '
                'Sign in with the new password.',
        scope: ApiScope.online,
        statusCode: status,
        code: code,
      );
    }

    if (status == 401) {
      return ApiFailure(
        kind: FailureKind.unauthorized,
        message: 'That is not the current password. Please try again.',
        scope: ApiScope.online,
        statusCode: status,
        code: 'current_password_incorrect',
      );
    }

    if (status == 400) {
      return ApiFailure(
        kind: failureKindForStatus(status),
        message: _safeDetail(
          res.body,
          fallback: 'That password cannot be used. Try another one.',
        ),
        scope: ApiScope.online,
        statusCode: status,
        code: 'http_400',
      );
    }

    return _googleFailure(res);
  }

  /// Verifies the signed-in account's email with a fresh Google ID token.
  /// The token is sent once and is never stored by the app.
  static Future<ApiResult<bool>> verifyEmailResult(String idToken) async {
    if (_onlineToken == null || _onlineToken!.isEmpty) {
      return ApiResult<bool>.failure(
        ApiFailure(
          kind: FailureKind.unavailable,
          message: 'Sign in to My Cloud first.',
          scope: ApiScope.online,
          code: 'not_signed_in',
        ),
      );
    }

    Future<http.Response> send() => _pooled
        .post(
          Uri.parse('$_onlineBaseUrl/api/v1/auth/verify-email'),
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer $_onlineToken',
          },
          body: jsonEncode({'id_token': idToken}),
        )
        .timeout(const Duration(seconds: 20));

    final requestStartedAt = DateTime.now().millisecondsSinceEpoch;
    if (kDebugMode) {
      AppLog.d('ApiService',
          'verify_email_request_started request_started_at_ms=$requestStartedAt');
    }

    try {
      var res = await send();

      // A plain 401 (no Google error code) means the J-Cloud access token
      // expired. A coded 401 must not be retried with a refreshed token.
      if (res.statusCode == 401 && _googleDetail(res.body)['code'] == null) {
        if (await refreshPhoneAccessToken()) {
          res = await send();
          // Check for revocation if retry still returns 401 or 403
          if (res.statusCode == 401 || res.statusCode == 403) {
            await checkRevocationOnAuthFailure(res.statusCode);
          }
        }
      } else if (res.statusCode == 403) {
        // Check for revocation on 403 without prior 401
        await checkRevocationOnAuthFailure(403);
      }

      final requestFinishedAt = DateTime.now().millisecondsSinceEpoch;
      final elapsedMs = requestFinishedAt - requestStartedAt;
      final detail = _googleDetail(res.body);
      final backendCode = detail['code'];

      if (kDebugMode) {
        AppLog.d(
          'ApiService',
          'verify_email_request_finished status=${res.statusCode} '
              'backend_code=${backendCode ?? 'none'} elapsed_ms=$elapsedMs',
        );
      }

      if (res.statusCode == 200) {
        return ApiResult<bool>.success(true);
      }

      AppLog.w('ApiService', 'Email verification refused: ${res.statusCode}');
      return ApiResult<bool>.failure(_googleFailure(res));
    } catch (e) {
      final requestFinishedAt = DateTime.now().millisecondsSinceEpoch;
      final elapsedMs = requestFinishedAt - requestStartedAt;
      if (kDebugMode) {
        AppLog.d(
          'ApiService',
          'verify_email_request_finished status=exception '
              'backend_code=none elapsed_ms=$elapsedMs',
        );
      }
      AppLog.w('ApiService', 'Email verification error: $e');
      return ApiResult<bool>.failure(
        _failureFromException(e, scope: ApiScope.online),
      );
    }
  }

  /// The F7 endpoints answer errors as {"detail": {"code", "message"}}.
  /// Returns 'code' and 'message' (each null when absent).
  static Map<String, String?> _googleDetail(String body) {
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

  /// User-facing wording for an F7 error code.
  static String _googleMessage(
      String? code, int status, String? serverMessage) {
    switch (code) {
      case 'google_link_required':
        return 'This email already has a  j-Cloud account. Enter its password '
            'once to link your Google account to it.';
      case 'google_account_mismatch':
        return 'That is a different Google account from the one linked to this '
            'j-Cloud account. Choose the linked Google account.';
      case 'google_email_mismatch':
        return 'Choose the Google account that uses this j-Cloud email '
            'address.';
      case 'google_already_linked':
        return 'That Google account is already linked to another j-Cloud account.';
      case 'google_reauth_required':
        return 'Google sign-in took too long. Try again and finish within '
            'five minutes.';
      case 'google_email_unverified':
        return 'Your Google email address is not verified. Verify it with Google, '
            'then try again.';
      case 'google_token_invalid':
        return 'Google sign-in could not be confirmed. Try again.';
      case 'google_not_configured':
      case 'google_unavailable':
        return 'Google sign-in is not available right now. Use email and password, '
            'or try again later.';
      case 'password_already_set':
        return 'This account already has a password.';
      case 'password_too_short':
        return 'Use at least 8 characters.';
      case 'password_too_long':
        return 'Use at most 128 characters.';
    }

    if (status == 401) return 'Wrong email or password. Please try again.';
    if (status >= 500) {
      return 'j-Cloud online is having trouble. Try again shortly.';
    }
    return serverMessage ?? 'Google sign-in did not complete. Try again.';
  }

  static ApiFailure _googleFailure(http.Response res) {
    final status = res.statusCode;

    if (status == 429) {
      return ApiFailure(
        kind: FailureKind.unavailable,
        message: onlineRateLimitMessage(res.body),
        scope: ApiScope.online,
        statusCode: status,
        code: 'rate_limited',
      );
    }

    final detail = _googleDetail(res.body);
    final code = detail['code'];
    final message = _googleMessage(code, status, detail['message']);

    final kind = (status == 409 || code == 'google_link_required')
        ? FailureKind.conflict
        : failureKindForStatus(status);

    return ApiFailure(
      kind: kind,
      message: message,
      scope: ApiScope.online,
      statusCode: status,
      code: code ?? 'http_$status',
    );
  }

  // The online backend answers: login 401 "Invalid email or password";
  // register 400 "Email already registered"; 422 for bad input; 429
  // with {"detail": {"message": ..., "retry_after": N}}.
  static ApiFailure _authFailure(
    http.Response res, {
    required bool registering,
  }) {
    final status = res.statusCode;

    if (status == 429) {
      return ApiFailure(
        kind: FailureKind.unavailable,
        message: onlineRateLimitMessage(res.body),
        scope: ApiScope.online,
        statusCode: status,
        code: 'rate_limited',
      );
    }

    final detail = _safeDetail(res.body, fallback: '');
    FailureKind kind = failureKindForStatus(status);
    String message;

    if (status == 401 && !registering) {
      message = 'Wrong email or password. Please try again.';
    } else if (registering &&
        (status == 409 ||
            (status == 400 &&
                detail.toLowerCase().contains('already registered')))) {
      kind = FailureKind.conflict;
      message = 'That email is already registered. Sign in instead.';
    } else if (status >= 500) {
      message = 'My Cloud online is having trouble. Try again shortly.';
    } else if (detail.isNotEmpty) {
      message = detail;
    } else {
      message = 'Check your details, then try again.';
    }

    return ApiFailure(
      kind: kind,
      message: message,
      scope: ApiScope.online,
      statusCode: status,
    );
  }

  /// The wait message from an online-backend 429, which puts a map
  /// (message + retry_after) in `detail` rather than a string.
  static String onlineRateLimitMessage(String body) {
    try {
      final decoded = jsonDecode(body);

      if (decoded is Map) {
        final detail = decoded['detail'];

        if (detail is Map && detail['message'] is String) {
          return detail['message'] as String;
        }

        if (detail is String && detail.trim().isNotEmpty) {
          return detail.trim();
        }
      }
    } catch (_) {
      // Not JSON; use the generic wording below.
    }

    return 'Too many attempts. Wait a moment, then try again.';
  }

  // ------------------------------------------------------------
  // REFRESH PHONE ACCESS TOKEN
  // ------------------------------------------------------------

  static Future<bool>? _phoneRefreshInFlight;

  // Prevent concurrent foreground callers from spending the same token twice.
  static Future<bool> refreshPhoneAccessToken() async {
    final pending = _phoneRefreshInFlight;
    if (pending != null) return await pending;
    final running = _refreshPhoneAccessTokenOnce();
    _phoneRefreshInFlight = running;
    try {
      return await running;
    } finally {
      if (identical(_phoneRefreshInFlight, running)) {
        _phoneRefreshInFlight = null;
      }
    }
  }

  static Future<bool> _refreshPhoneAccessTokenOnce() async {
    _lastRefreshUnreachable = false;

    if (_phoneRefreshToken == null || _phoneRefreshToken!.isEmpty) {
      AppLog.w('ApiService', 'No phone refresh token available.');

      return false;
    }

    final refreshEpoch = notificationSessionChanges.value;
    final presentedRefresh = _phoneRefreshToken;

    try {
      final res = await _pooled
          .post(
            Uri.parse(
              '$_onlineBaseUrl/api/v1/auth/phone-refresh',
            ),
            headers: {
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'refresh_token': presentedRefresh,
            }),
          )
          .timeout(const Duration(seconds: 15));

      if (refreshEpoch != notificationSessionChanges.value ||
          _phoneRefreshToken != presentedRefresh) {
        return false;
      }

      if (kDebugMode) {
        print(
          'PHONE REFRESH STATUS: ${res.statusCode}',
        );

        // Refresh responses contain credentials; never log their body.
      }

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);

        final newToken = data['access_token'] ?? data['token'];

        if (newToken == null || newToken.toString().isEmpty) {
          return false;
        }

        _onlineToken = newToken.toString();

        // --------------------------------------------------------
        // ROTATION (Stage 3)
        //
        // The backend issues a NEW refresh token on every successful
        // refresh and spends the presented one. The replacement must
        // be stored, or the next refresh would present a spent token.
        // --------------------------------------------------------

        final rotatedRefresh =
            data['refresh_token'] ?? data['phone_refresh_token'];

        if (rotatedRefresh != null && rotatedRefresh.toString().isNotEmpty) {
          _phoneRefreshToken = rotatedRefresh.toString();
        }

        await _writeSecure(_secureOnlineToken, _onlineToken!);

        if (_phoneRefreshToken != null && _phoneRefreshToken!.isNotEmpty) {
          await _writeSecure(_secureRefreshToken, _phoneRefreshToken!);
        }

        AppLog.i('ApiService', 'Phone access token refreshed.');

        return true;
      }

      // D07b: 401 here means the refresh token itself was refused -
      // reused, revoked, invalid or expired. Sign out completely.
      if (res.statusCode == 401) {
        await _forceSignOut();

        return false;
      }

      if (res.statusCode >= 500) {
        _lastRefreshUnreachable = true;
      }

      AppLog.w('ApiService', 'Phone token refresh failed.');

      return false;
    } catch (e) {
      _lastRefreshUnreachable = true;

      if (kDebugMode) {
        print(
          'MY CLOUD: Phone token refresh error → $e',
        );
      }

      return false;
    }
  }

  /// Online GET helper: sends an authorized GET to the Online Backend,
  /// refreshing the phone access token once on 401/403 and checking
  /// for revocation if the retry still fails.
  static Future<http.Response?> _onlineGet(
    String endpoint,
  ) async {
    if (_onlineToken == null || _onlineToken!.isEmpty) {
      AppLog.w('ApiService', 'No online access token available.');

      return null;
    }

    final url = '$_onlineBaseUrl$endpoint';

    try {
      // ----------------------------------------------------------
      // FIRST REQUEST
      // ----------------------------------------------------------

      var response = await _pooled.get(
        Uri.parse(url),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $_onlineToken',
        },
      ).timeout(
        const Duration(seconds: 10),
      );

      // ----------------------------------------------------------
      // ACCESS TOKEN EXPIRED
      // ----------------------------------------------------------

      if (response.statusCode == 401) {
        AppLog.d(
          'ApiService',
          'Online token expired. Trying phone token refresh…',
        );

        final refreshed = await refreshPhoneAccessToken();

        if (!refreshed) {
          AppLog.w('ApiService', 'Could not refresh online token.');

          return response;
        }

        AppLog.d('ApiService', 'Online token refreshed. Retrying request…');

        // --------------------------------------------------------
        // RETRY WITH NEW TOKEN
        // --------------------------------------------------------

        response = await _pooled.get(
          Uri.parse(url),
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer $_onlineToken',
          },
        ).timeout(
          const Duration(seconds: 10),
        );

        // Check for revocation if retry still returns 401 or 403
        if (response.statusCode == 401 || response.statusCode == 403) {
          await checkRevocationOnAuthFailure(response.statusCode);
        }
      } else if (response.statusCode == 403) {
        // Check for revocation on 403 without prior 401
        await checkRevocationOnAuthFailure(403);
      }

      return response;
    } catch (e) {
      AppLog.e('ApiService', 'Online GET failed', error: e);

      return null;
    }
  }

  /// Fetches the user's subscription status from the Online Backend.
  ///
  /// Returns null when signed out or unreachable. Caches the result
  /// within [subscriptionStatusTtl] to avoid repeated round trips.
  static Future<Map<String, dynamic>?> fetchSubscriptionStatus({
    bool forceRefresh = false,
  }) async {
    // F3: within the TTL window, hand back the last successful answer
    // without a second round trip. Never reached while signed out, and
    // never reached with forceRefresh set - those always go to the wire.
    final fetchedAt = _subscriptionFetchedAt;

    if (!forceRefresh &&
        fetchedAt != null &&
        DateTime.now().difference(fetchedAt) < subscriptionStatusTtl) {
      return _subscriptionLastData;
    }

    try {
      if (_onlineToken == null || _onlineToken!.isEmpty) {
        _setOnlineCheck('signed_out');

        return null;
      }

      final res = await _onlineGet(
        '/api/v1/subscriptions/status',
      );

      if (res == null) {
        AppLog.w('ApiService', 'Could not reach Online Backend.');

        _setOnlineCheck('unreachable');

        return null;
      }

      if (kDebugMode) {
        print(
          'SUBSCRIPTION STATUS: '
          '${res.statusCode}',
        );

        print(
          'SUBSCRIPTION RESPONSE: '
          '${res.body}',
        );
      }

      if (res.statusCode == 200) {
        final data = Map<String, dynamic>.from(
          jsonDecode(res.body),
        );

        _subscriptionPlan = data['plan']?.toString() ?? 'Locked';

        _subscriptionStatus = data['status']?.toString() ?? 'inactive';

        _subscriptionIsTrial = data['is_trial'] == true;

        _subscriptionTrialEligible = data['trial_eligible'] == true;

        _subscriptionCanBuyPremium = parseCanBuyPremium(
          data['can_buy_premium'],
        );

        final trialExpiresAt = data['trial_expires_at']?.toString();
        _subscriptionTrialExpiresAt =
            (trialExpiresAt == null || trialExpiresAt.isEmpty)
                ? null
                : trialExpiresAt;

        final trialDays = data['trial_days_remaining'];
        _subscriptionTrialDaysRemaining = trialDays is int
            ? trialDays
            : int.tryParse(trialDays?.toString() ?? '');

        final prefs = await SharedPreferences.getInstance();

        await prefs.setString(
          'subscription_plan',
          _subscriptionPlan,
        );

        await prefs.setString(
          'subscription_status',
          _subscriptionStatus,
        );

        await prefs.setBool(
          'subscription_is_trial',
          _subscriptionIsTrial,
        );

        _subscriptionFetchedAt = DateTime.now();
        _subscriptionLastData = data;

        return data;
      }

      _setOnlineCheck('unreachable');

      return null;
    } catch (e) {
      AppLog.e('ApiService', 'fetchSubscriptionStatus error', error: e);

      return null;
    }
  }

  // ------------------------------------------------------------
  // LOCAL SESSION RENEWAL
  // ------------------------------------------------------------

  /// Throttle for passive background renewals triggered by a degraded
  /// `online_signin == 'unavailable'` on a successful `/system/info`.
  ///
  /// Prevents hammering the LAN endpoint during a long online sign-in
  /// outage while still allowing the recovery path to run.
  static final Duration _cloudOfflineRenewalThrottle = Duration(seconds: 60);

  static DateTime? _lastCloudOfflineRenewalAt;

  static Future<LocalRenewalResult>? _localRenewalInFlight;

  /// Schedule a passive background `renewLocalSession()` when the laptop is
  /// reachable but its online sign-in is unavailable.
  ///
  /// Runs off the critical UI path and is deduplicated by
  /// `_localRenewalInFlight`. Returns without renewing while inside the
  /// throttle window. A 401/429/5xx from `renewLocalSession` itself is not
  /// re-throttled here — that classification is handled inside it.
  static Future<void> maybeRenewLocalSessionForCloudOffline() async {
    if (_onlineToken == null || _onlineToken!.isEmpty) {
      AppLog.w('ApiService',
          'No online access token; skipping cloud-offline renewal.');
      return;
    }

    final now = DateTime.now();
    if (_lastCloudOfflineRenewalAt != null &&
        now.difference(_lastCloudOfflineRenewalAt!) <
            _cloudOfflineRenewalThrottle) {
      return;
    }

    _lastCloudOfflineRenewalAt = now;

    // Fire off the critical path; callers don't await the result.
    unawaited(renewLocalSession().then((result) {
      if (kDebugMode) {
        print('BAD NETWORK CONNECTION: passive renewal ${result.success} '
            'kind=${result.kind}');
      }
    }));
  }

  /// Renew the local laptop session using the phone's online access token.
  ///
  /// On HTTP 401 (phone access token expired) attempts one phone-token
  /// refresh and retries the renewal exactly once, so there is no recursive
  /// retry loop. Phone refresh failures are classified as temporary or
  /// permanent just like any other renewal outcome.
  static Future<LocalRenewalResult> renewLocalSession() async {
    final pending = _localRenewalInFlight;
    if (pending != null) return await pending;
    final running = _renewLocalSessionOnce();
    _localRenewalInFlight = running;
    try {
      return await running;
    } finally {
      if (identical(_localRenewalInFlight, running)) {
        _localRenewalInFlight = null;
      }
    }
  }

  static Future<LocalRenewalResult> _renewLocalSessionOnce() async {
    if (_onlineToken == null || _onlineToken!.isEmpty) {
      AppLog.w(
          'ApiService', 'No online access token available for local renewal.');
      return const LocalRenewalResult(
        success: false,
        kind: RenewalFailureKind.permanent,
      );
    }

    try {
      final res = await _pooled.post(
        Uri.parse('$_baseUrl/api/v1/auth/local-renewal'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $_onlineToken',
        },
      ).timeout(const Duration(seconds: 15));

      if (kDebugMode) {
        print('LOCAL RENEWAL STATUS: ${res.statusCode}');
      }

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final localToken = data['local_token'];
        final expiresAt = data['expires_at'];

        if (localToken == null || localToken.toString().isEmpty) {
          return const LocalRenewalResult(
            success: false,
            kind: RenewalFailureKind.permanent,
          );
        }

        _localToken = localToken.toString();
        await _writeSecure(_secureLocalToken, _localToken!);

        AppLog.i('ApiService', 'Local session renewed, expires at $expiresAt');
        return const LocalRenewalResult(success: true);
      }

      // 401 = phone access token invalid or expired → try phone refresh,
      // then retry renewal exactly once.
      if (res.statusCode == 401) {
        AppLog.w('ApiService',
            'Local renewal failed: online token invalid or expired');

        final refreshed = await refreshPhoneAccessToken();
        if (refreshed) {
          // Retry once with the new online access token.
          final retryRes = await _pooled.post(
            Uri.parse('$_baseUrl/api/v1/auth/local-renewal'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $_onlineToken',
            },
          ).timeout(const Duration(seconds: 15));

          if (kDebugMode) {
            print('LOCAL RENEWAL RETRY STATUS: ${retryRes.statusCode}');
          }

          if (retryRes.statusCode == 200) {
            final data = jsonDecode(retryRes.body);
            final localToken = data['local_token'];
            final expiresAt = data['expires_at'];

            if (localToken != null && localToken.toString().isNotEmpty) {
              _localToken = localToken.toString();
              await _writeSecure(_secureLocalToken, _localToken!);
              AppLog.i('ApiService',
                  'Local session renewed after phone refresh, expires at $expiresAt');
              return const LocalRenewalResult(success: true);
            }
          }

          // Retry also failed. Classify by its status.
          return _classifyRenewalStatus(retryRes.statusCode);
        }

        // Phone refresh failed. Classify it:
        // - temporary (network / 503 / 429 / 5xx) → preserve credentials
        // - permanent (401 refresh-token refused) → _forceSignOut already ran
        if (_lastRefreshUnreachable) {
          AppLog.w('ApiService',
              'Phone refresh temporarily failed; preserving local token.');
          return const LocalRenewalResult(
            success: false,
            kind: RenewalFailureKind.temporary,
          );
        }
        // _forceSignOut() was already called inside refreshPhoneAccessToken()
        // for a definitive 401. Credentials are already cleared.
        return const LocalRenewalResult(
          success: false,
          kind: RenewalFailureKind.permanent,
        );
      }

      // 403 = device revoked. 404 = device not registered / no device identity.
      // Both are permanent: the local session cannot be trusted.
      if (res.statusCode == 403 || res.statusCode == 404) {
        AppLog.w('ApiService',
            'Local renewal failed: device revoked or not registered (${res.statusCode})');
        return LocalRenewalResult(
          success: false,
          statusCode: res.statusCode,
          code: _errorCode(res),
          kind: RenewalFailureKind.permanent,
        );
      }

      // 408/425/429/5xx = temporary backend or network problem.
      if (res.statusCode >= 500 ||
          res.statusCode == 408 ||
          res.statusCode == 425 ||
          res.statusCode == 429) {
        AppLog.w('ApiService',
            'Local renewal failed: temporary server problem (${res.statusCode})');
        return const LocalRenewalResult(
          success: false,
          kind: RenewalFailureKind.temporary,
        );
      }

      // Any other status (400, etc.) is treated as permanent.
      return const LocalRenewalResult(
        success: false,
        kind: RenewalFailureKind.permanent,
      );
    } catch (e) {
      // SocketException, TimeoutException, HttpException, etc. = temporary.
      AppLog.w('ApiService', 'Local renewal error: $e');
      return const LocalRenewalResult(
        success: false,
        kind: RenewalFailureKind.temporary,
      );
    }
  }

  /// Classify a non-200 renewal response status into temporary or permanent.
  static LocalRenewalResult _classifyRenewalStatus(int statusCode,
      {String? code}) {
    if (statusCode == 403 || statusCode == 404) {
      return LocalRenewalResult(
        success: false,
        statusCode: statusCode,
        code: code,
        kind: RenewalFailureKind.permanent,
      );
    }
    if (statusCode >= 500 ||
        statusCode == 408 ||
        statusCode == 425 ||
        statusCode == 429) {
      return const LocalRenewalResult(
        success: false,
        kind: RenewalFailureKind.temporary,
      );
    }
    // 401 (retry also failed) and anything else → permanent.
    return const LocalRenewalResult(
      success: false,
      kind: RenewalFailureKind.permanent,
    );
  }

  /// Get system status from laptop (public endpoint, no auth).
  static Future<Map<String, dynamic>?> getSystemStatus() async {
    try {
      final res = await _pooled.get(
        Uri.parse('$_baseUrl/api/v1/system/status'),
        headers: {'Content-Type': 'application/json'},
      ).timeout(const Duration(seconds: 5));

      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>?;
      }
      return null;
    } catch (e) {
      AppLog.w('ApiService', 'getSystemStatus error: $e');
      return null;
    }
  }

  // ------------------------------------------------------------
  // REVOCATION CHECKS (D07b)
  // ------------------------------------------------------------
  //
  // These were moved from OnlineService to break a circular import:
  // api_service.dart was importing online_service.dart just for these,
  // while online_service.dart imports api_service.dart heavily.
  //
  /// Checks whether the authenticated user's device or account has been
  /// revoked. Returns true if a revocation was detected and the local session
  /// was cleared. Returns false if no revocation or on error.
  static Future<bool> checkRevocation() async {
    try {
      var token = await _readSecure(_secureOnlineToken);

      if (token == null || token.isEmpty) {
        return false;
      }

      // The identity is ACCOUNT-BOUND: only the id registered under this
      // token's account may be checked. A value left by another account
      // is never sent, because its 403/404 would look like a revocation
      // of a device this account does not own.
      final accountId = await currentAccountId(token: token);

      final deviceId =
          accountId == null ? null : await PhoneDeviceIdentity.read(accountId);

      if (deviceId == null || deviceId.isEmpty) {
        if (kDebugMode) {
          print('ApiService: No account-bound phone device ID for revocation');
        }
        return false;
      }

      var res = await _pooled.get(
        Uri.parse('$_onlineBaseUrl/api/v1/devices/$deviceId/revocation-check'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $token',
        },
      ).timeout(const Duration(seconds: 15));

      if (res.statusCode == 401) {
        if (kDebugMode) {
          print(
              'ApiService: Revocation check token expired. Trying refresh...');
        }

        final refreshed = await refreshPhoneAccessToken();

        if (!refreshed) {
          return false;
        }

        token = await _readSecure(_secureOnlineToken);

        if (token == null || token.isEmpty) {
          return false;
        }

        if (kDebugMode) {
          print('ApiService: Retrying revocation check...');
        }

        res = await _pooled.get(
          Uri.parse(
              '$_onlineBaseUrl/api/v1/devices/$deviceId/revocation-check'),
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer $token',
          },
        ).timeout(const Duration(seconds: 15));

        // If retry still returns 401 or 403, treat as potential revocation
        if (res.statusCode == 401 || res.statusCode == 403) {
          if (kDebugMode) {
            print(
                'ApiService: Revocation check auth failure after refresh - treating as revocation');
          }
          await _clearDeletedAccountSession();
          return true;
        }
      }

      if (kDebugMode) {
        print('ApiService revocation-check status: ${res.statusCode}');
        print('ApiService revocation-check response: ${res.body}');
      }

      if (res.statusCode == 404) {
        // Device not found - account deleted or device revoked
        if (kDebugMode) {
          print(
              'ApiService: Revocation check 404 - account deleted or device revoked');
        }
        await _clearDeletedAccountSession();
        return true;
      }

      if (res.statusCode != 200) {
        if (kDebugMode) {
          print('ApiService: Revocation check failed: ${res.statusCode}');
        }
        return false;
      }

      final data = jsonDecode(res.body);
      if (data['revoked'] == true) {
        if (kDebugMode) {
          print('ApiService: REVOCATION DETECTED - ${data['events']}');
        }
        await _clearDeletedAccountSession();
        return true;
      }

      return false;
    } catch (e) {
      if (kDebugMode) {
        print('ApiService checkRevocation error: $e');
      }
      return false;
    }
  }

  /// Checks for revocation when an authenticated request fails with
  /// 401 (after token refresh) or 403. Call this after a request
  /// returns an auth failure that isn't just an expired token.
  ///
  /// Returns true if revocation was detected and session cleared.
  static Future<bool> checkRevocationOnAuthFailure(int statusCode) async {
    if (statusCode != 401 && statusCode != 403) {
      return false;
    }
    return await checkRevocation();
  }

  /// Public entry point used by OnlineService when the account itself
  /// has been deleted. Same clearing as a detected revocation, so the
  /// laptop session cannot outlive the account that owned it.
  static Future<void> handleDeletedAccount() => _clearDeletedAccountSession();

  /// Clears every local credential for an account that no longer exists.
  ///
  /// The access token may still be valid for up to an hour, and the
  /// refresh token is stored server-side on a row that has been
  /// deleted, so both must be dropped locally as soon as deletion is
  /// confirmed.
  static Future<void> _clearDeletedAccountSession() async {
    // Capture the owner before clearSession() drops the account token:
    // the identity that must be forgotten belongs to the account whose
    // session the backend just ended.
    final accountId = await currentAccountId();

    await clearSession();

    // A revoked device or deleted account must not keep laptop access.
    // clearSession() deliberately leaves the laptop session alone for a
    // normal account logout; here the pairing itself is no longer
    // trustworthy, so drop the local session, its saved address and any
    // preview image fetched under it.
    _localToken = null;

    await _deleteSecure(_secureLocalToken);

    _localAddress = null;

    _clearImageCache();

    await _deleteSecure(_secureOnlineToken);

    // The account's registered phone identity is no longer trustworthy:
    // a later sign-in must register a fresh one instead of presenting an
    // identity the backend has revoked or deleted. Other accounts' keys
    // are untouched, so switching back to them reuses their own id.
    if (accountId != null) {
      await PhoneDeviceIdentity.clear(accountId);

      // A revoked device or deleted account must not keep laptop access.
      // Forget this account's selected laptop so it cannot silently
      // reconnect to (or be re-selected for) an account whose pairing is
      // no longer trustworthy. Other accounts' paired laptop ids are
      // untouched - they use their own keys.
      await PairedLaptopDeviceId.clear(accountId);
    } else {
      // Cannot attribute the unscoped legacy value; it must not linger.
      await PhoneDeviceIdentity.clearLegacy();
    }

    // Also clear any legacy plain-text copy and the saved laptop address.
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_secureOnlineToken);
      await prefs.remove(_savedLocalAddressKey);
    } catch (_) {
      // best effort
    }

    _setOnlineCheck('signed_out');

    if (onSignedOut != null) {
      onSignedOut!();
    }
  }

  // ------------------------------------------------------------
  // ALLOWED FOLDERS
  // ------------------------------------------------------------

  /// Runs [fn], and if it returns an ApiResult with a 401 status,
  /// retries it once after refreshing the phone access token.
  static Future<T> _retryOnceOnLocal401<T>(Future<T> Function() fn) async {
    var result = await fn();

    if (result is ApiResult<dynamic> && result.failure?.statusCode == 401) {
      // A 401 from a LAPTOP endpoint means the local session expired,
      // not that the phone access token did. Renew the local session
      // (the renewal flow refreshes the phone token only if needed),
      // then retry once with the new local token.
      final renewed = await _handleUnauthorized();

      if (renewed) {
        result = await fn();
      }
    }

    return result;
  }

  static Future<ApiResult<List<Map<String, dynamic>>>>
      fetchAllowedFoldersResult() async {
    return _retryOnceOnLocal401(() async {
      try {
        final res = await _pooled
            .get(
              Uri.parse(
                '$_baseUrl/api/v1/folders/allowed',
              ),
              headers: _authHeaders(),
            )
            .timeout(dataRequestTimeout);

        if (res.statusCode == 200) {
          final data = jsonDecode(res.body);

          if (data is List) {
            return ApiResult<List<Map<String, dynamic>>>.success(
              List<Map<String, dynamic>>.from(data),
            );
          }

          return ApiResult<List<Map<String, dynamic>>>.error(
            FailureKind.malformedResponse,
            defaultMessageFor(FailureKind.malformedResponse),
            scope: ApiScope.laptop,
            statusCode: res.statusCode,
          );
        }

        if (res.statusCode == 401) {
          return ApiResult<List<Map<String, dynamic>>>.error(
            FailureKind.unauthorized,
            defaultMessageFor(FailureKind.unauthorized, scope: ApiScope.laptop),
            scope: ApiScope.laptop,
            statusCode: 401,
          ); // trigger retry
        }

        if (kDebugMode) {
          print(
            'ApiService: Fetch allowed folders failed -> '
            '${res.statusCode}: ${res.body}',
          );
        }

        return ApiResult<List<Map<String, dynamic>>>.failure(
          _failureFromResponse(res),
        );
      } catch (e) {
        if (kDebugMode) {
          print(
            'ApiService: Fetch allowed folders error -> $e',
          );
        }

        return ApiResult<List<Map<String, dynamic>>>.failure(
          _failureFromException(e),
        );
      }
    });
  }

  /// Legacy shape. Prefer [fetchAllowedFoldersResult].
  static Future<List<Map<String, dynamic>>> fetchAllowedFolders() async {
    final result = await fetchAllowedFoldersResult();

    return result.orElse(<Map<String, dynamic>>[]);
  }

  static Future<bool> removeAllowedFolder(
    int folderId,
  ) async {
    var res = await _pooled
        .delete(
          Uri.parse(
            '$_baseUrl/api/v1/folders/allowed/$folderId',
          ),
          headers: _authHeaders(),
        )
        .timeout(const Duration(seconds: 15));

    if (res.statusCode == 401) {
      final renewed = await _handleUnauthorized();
      if (renewed) {
        res = await _pooled
            .delete(
              Uri.parse(
                '$_baseUrl/api/v1/folders/allowed/$folderId',
              ),
              headers: _authHeaders(),
            )
            .timeout(const Duration(seconds: 15));
      } else {
        return false;
      }
    }

    if (kDebugMode) {
      print(
        'ApiService: Remove folder status -> '
        '${res.statusCode}',
      );

      print(
        'ApiService: Remove folder response -> '
        '${res.body}',
      );
    }

    return res.statusCode == 200;
  }

  static Future<bool> allowFolder({
    required String folderAlias,
    required String absolutePath,
  }) async {
    var res = await _pooled
        .post(
          Uri.parse(
            '$_baseUrl/api/v1/folders/allow',
          ),
          headers: _authHeaders(),
          body: jsonEncode({
            'folder_alias': folderAlias,
            'absolute_path': absolutePath,
          }),
        )
        .timeout(const Duration(seconds: 15));

    if (res.statusCode == 401) {
      final renewed = await _handleUnauthorized();
      if (renewed) {
        res = await _pooled
            .post(
              Uri.parse(
                '$_baseUrl/api/v1/folders/allow',
              ),
              headers: _authHeaders(),
              body: jsonEncode({
                'folder_alias': folderAlias,
                'absolute_path': absolutePath,
              }),
            )
            .timeout(const Duration(seconds: 15));
      } else {
        return false;
      }
    }

    if (kDebugMode) {
      print(
        'ApiService: Allow folder status -> '
        '${res.statusCode}',
      );

      print(
        'ApiService: Allow folder response -> '
        '${res.body}',
      );
    }

    return res.statusCode == 200 || res.statusCode == 201;
  }

  // ------------------------------------------------------------
  // UPLOAD FILE
  // ------------------------------------------------------------

  static Future<bool> uploadFile({
    required File file,
    String? destinationDirectory,
    void Function(double)? onProgress,
  }) async {
    try {
      final uri = Uri.parse(
        '$_baseUrl/api/v1/files/upload',
      ).replace(
        queryParameters: {
          if (destinationDirectory != null && destinationDirectory.isNotEmpty)
            'destination_directory': destinationDirectory,
        },
      );

      final request = http.MultipartRequest(
        'POST',
        uri,
      );

      AppLog.d('ApiService', 'uploadFile: request created');

      if (_localToken != null && _localToken!.isNotEmpty) {
        request.headers['Authorization'] = 'Bearer $_localToken';
      }

      request.files.add(
        await http.MultipartFile.fromPath(
          'file',
          file.path,
        ),
      );

      AppLog.d('ApiService', 'uploadFile: sending request');

      final streamedResponse = await request.send();

      AppLog.d('ApiService', 'uploadFile: response received');

      AppLog.d(
        'ApiService',
        'uploadFile: status = ${streamedResponse.statusCode}',
      );

      final response = await http.Response.fromStream(
        streamedResponse,
      );

      AppLog.body('ApiService', 'uploadFile: response body =', response.body);

      if (response.statusCode == 401) {
        final renewed = await _handleUnauthorized();
        if (renewed) {
          // Retry the upload once with fresh token
          final retryRequest = http.MultipartRequest('POST', uri);
          if (_localToken != null && _localToken!.isNotEmpty) {
            retryRequest.headers['Authorization'] = 'Bearer $_localToken';
          }
          retryRequest.files.add(
            await http.MultipartFile.fromPath(
              'file',
              file.path,
            ),
          );
          final retryStreamed = await retryRequest.send();
          final retryResponse = await http.Response.fromStream(retryStreamed);
          return retryResponse.statusCode == 200 ||
              retryResponse.statusCode == 201;
        }
        return false;
      }

      return response.statusCode == 200 || response.statusCode == 201;
    } catch (e) {
      if (kDebugMode) {
        print(
          'ApiService: Upload error -> $e',
        );
      }

      return false;
    }
  }

  // ------------------------------------------------------------
  // PAIR LAPTOP
  // ------------------------------------------------------------

  /// D54: turn the laptop's refusal into a message for the user.
  static String _pairErrorMessage(http.Response res) {
    String? detail;

    try {
      final body = jsonDecode(res.body);

      if (body is Map && body['detail'] is String) {
        detail = body['detail'] as String;
      }
    } catch (_) {
      detail = null;
    }

    if (res.statusCode == 400 &&
        (detail == null || detail == 'Invalid pairing code')) {
      return 'Pairing failed. Check the code and try again.';
    }

    if (detail != null && detail.isNotEmpty) {
      return detail;
    }

    return 'Pairing failed (error ${res.statusCode}). Please try again.';
  }

  /// The old plain-HTTP pairing. Refused since S9 (owner decision,
  /// 10 Oct): the online sign-in must never travel unencrypted. Use
  /// startSecurePairing() and finishSecurePairing().
  static Future<bool> pairLaptop(
    String pairingCode, {
    bool reactivate = false,
  }) async {
    lastPairError = 'Pairing now uses a check code. Open Pair Your Laptop '
        'and tap Start pairing.';
    lastPairInProgress = false;

    return false;
  }

  // ------------------------------------------------------------
  // S9: CHECK-CODE PAIRING
  // ------------------------------------------------------------
  //
  // 1. Find the laptop on Wi-Fi at https://<ip>:8443 (its health
  //    reply lists "lan_tls"). Any certificate is accepted at this
  //    point, but each one seen is recorded and nothing secret is
  //    sent.
  // 2. pair/start -> session, the laptop's certificate fingerprint and
  //    a commitment to the laptop's random value. The fingerprint must
  //    equal the one certificate this phone actually saw.
  // 3. pair/reveal with this phone's random value -> the laptop's
  //    value, checked against the commitment. Both sides now work out
  //    the same 6-digit code; the laptop shows its copy.
  // 4. The user types the laptop's code. Only if it equals this
  //    phone's copy is the online sign-in sent (pair), over a
  //    connection that accepts only that fingerprint. The fingerprint
  //    is saved only after the laptop accepts.
  //
  // A laptop without "lan_tls" is refused (owner decision, 10 Oct):
  // there is no fallback to the old plain-HTTP pairing.

  static const String _pairCommitLabel = 'j-cloud-pair-commit-v1';
  static const String _pairCodeLabel = 'j-cloud-pair-code-v1';

  static String? _pairBase;
  static String? _pairSessionId;
  static String? _pairFingerprint;
  static String? _pairExpectedCode;
  static int _pairMismatches = 0;

  /// True after a failure that needs a fresh start (session ended,
  /// laptop locked, identity check failed).
  static bool lastPairNeedsRestart = false;

  /// True when starting a new pairing found an unfinished attempt for
  /// this account. The user must confirm replacement; no secret is
  /// created until they do.
  static bool lastPairNeedsRecoveryReplace = false;

  /// The pending attempt that replacement would end.
  static String? lastPairRecoveryAttemptId;

  /// True when the last read-only check learned that the unfinished
  /// pairing this phone held is gone: the account answered that no
  /// attempt is pending while a draft was still stored here. The draft
  /// was then discarded, because the account is the authority on
  /// whether an attempt survives and a draft for an ended attempt can
  /// never be resumed. Reset by the next check; read by the pairing
  /// screen to say so honestly instead of showing a fresh start.
  static bool lastPairRecoveryExpired = false;

  /// Set only after the user confirmed replacement of that attempt.
  static String? _pairReplaceAttemptId;

  /// TESTING SEAM for the Resume request. Production uses the pinned
  /// client below. Never set outside tests.
  static http.Client? _resumeClientForTesting;

  static void setResumeClientForTesting(http.Client? client) {
    _resumeClientForTesting = client;
  }

  /// True while a check code is showing on the laptop.
  static bool get securePairingInProgress => _pairSessionId != null;

  static void cancelSecurePairing() {
    _pairBase = null;
    _pairSessionId = null;
    _pairFingerprint = null;
    _pairExpectedCode = null;
    _pairMismatches = 0;
  }

  /// TESTING SEAM: populate the private pairing state so
  /// finishSecurePairing() can be exercised without running the full
  /// startSecurePairing() handshake.
  static void setPairingStateForTesting({
    required String base,
    required String sessionId,
    required String fingerprint,
    required String expectedCode,
  }) {
    _pairBase = base;
    _pairSessionId = sessionId;
    _pairFingerprint = fingerprint;
    _pairExpectedCode = expectedCode;
    _pairMismatches = 0;
  }

  /// TESTING SEAM: the pairing request talks to the laptop through a
  /// certificate-pinned dart:io client (LaptopTrust.clientPinnedTo). The
  /// Flutter test binding answers every real HttpClient with 400, so a
  /// test that must inspect the pairing request's persistence side
  /// effects injects a scripted transport here. Production always keeps
  /// the pinned client below; this is never set outside tests.
  static http.Client? _pairingClientForTesting;

  static void setPairingClientForTesting(http.Client? client) {
    _pairingClientForTesting = client;
  }

  static String? _pairErrorCode(http.Response res) {
    try {
      final body = jsonDecode(res.body);

      if (body is Map && body['code'] is String) {
        return body['code'] as String;
      }
    } catch (_) {
      // Fall through to the header.
    }

    return res.headers['x-jcloud-error'];
  }

  static bool _healthHasLanTls(String body) {
    try {
      final data = jsonDecode(body);

      if (data is! Map || data['service'] != 'j-cloud-laptop') return false;

      final features = data['features'];

      return features is List && features.contains('lan_tls');
    } catch (_) {
      return false;
    }
  }

  static Future<String?> _probeSecureLaptop(
    http.Client client,
    String base,
  ) async {
    try {
      final res = await client
          .get(Uri.parse('$base/api/v1/health'))
          .timeout(const Duration(seconds: 3));

      if (res.statusCode == 200 && _healthHasLanTls(res.body)) return base;
    } catch (_) {
      // Not a J-Cloud laptop with secure pairing.
    }

    return null;
  }

  static Future<String?> _findSecureLaptop(http.Client client) async {
    final saved = _localAddress;

    if (saved != null && saved.startsWith('https://')) {
      final found = await _probeSecureLaptop(client, saved);

      if (found != null) return found;
    }

    final phoneIp = await _getLocalIpAddress();

    if (phoneIp == null) return null;

    final parts = phoneIp.split('.');

    if (parts.length != 4) return null;

    final subnet = '${parts[0]}.${parts[1]}.${parts[2]}';

    // Same hosts as discoverLaptop().
    for (int start = 200; start <= 220; start += 20) {
      final end = (start + 19).clamp(1, 254);

      final futures = <Future<String?>>[];

      for (int host = start; host <= end; host++) {
        futures.add(
          _probeSecureLaptop(
            client,
            'https://$subnet.$host:${LaptopTrust.lanPort}',
          ),
        );
      }

      final results = await Future.wait(futures);

      for (final result in results) {
        if (result != null) return result;
      }
    }

    return null;
  }

  static bool _onlySeen(
    Map<String, Set<String>> seen,
    String host,
    String fingerprint,
  ) {
    final certs = seen[host];

    return certs != null && certs.length == 1 && certs.first == fingerprint;
  }

  static const String _pairIdentityError =
      "This laptop's identity could not be confirmed, so pairing was "
      'stopped. Make sure you are on your own Wi-Fi, then try again.';

  static const String _pairUnreachableError =
      'Could not reach your laptop. Make sure My Cloud Server is running, '
      'then try again.';

  /// A pairing-submit timeout, which is an unknown outcome rather than a
  /// failure (Decisions 22 and 23, E-4).
  ///
  /// /api/v1/system/pair bounds strictly more work than a Resume claim: the
  /// laptop refreshes the online token against the account backend,
  /// registers the device with the account backend, resolves the local
  /// user, drops the superseded sessions and stores two tokens before it
  /// answers. Measured end to end at 42.7s on 2026-12-05 (see the backend
  /// repo's PAIR_SYSTEM_PAIR_TIMEOUT_FIX_DESIGN.md section 1), so a reply can
  /// be lost *after* that work is finished -- the laptop's own log shows
  /// "Active pairing saved" landing after the phone had stopped listening.
  /// Reporting "could not reach your laptop" would read as a clean failure
  /// and invite a retry against a pairing that may already have succeeded;
  /// reporting success would be a fabrication. The honest answer is that
  /// the outcome is not known, with the two observations that settle it.
  static const String _pairSubmitTimeoutError =
      'Your laptop did not reply in time, so it is not known whether pairing '
      'finished. Check your laptop: if it now shows your files, pairing is '
      'done; if it still shows the code, tap Start pairing again. Nothing was '
      'repeated automatically.';

  /// How long one /api/v1/system/pair submit may take.
  ///
  /// Chosen from measurement, not preference, for the same reason
  /// [_recoveryTimeout] is 30s: a cut-off is an unknown outcome, not a
  /// failure (Decisions 22 and 23), so the bound has to clear the work it is
  /// bounding rather than interrupt it. The previous 20s was *half* the
  /// measured worst case, so a legitimate pairing was cut off on the phone
  /// while the server was still writing intent. 60s is 1.4x that worst case
  /// and still inside the pairing session TTL, so a phone cannot hold a
  /// session open indefinitely.
  static const Duration _pairingSubmitTimeout = Duration(seconds: 60);

  /// A Resume timeout, which is an unknown outcome rather than a
  /// failure (Decisions 22 and 23, E-4).
  ///
  /// While the laptop completes Resume it deletes the account's other
  /// laptop sessions and mints the local session before it answers, so a
  /// reply can be lost *after* the work is done. Reporting "could not
  /// reach your laptop" would read as a clean failure and invite a retry
  /// against pairing that may already have succeeded; reporting success
  /// would be a fabrication. The honest answer is that the outcome is
  /// not known, with the two observations that settle it.
  static const String _pairResumeUnknownError =
      'The laptop did not reply in time, so it is not known whether '
      'Resume finished. Check your laptop: if it now shows your files, '
      'Resume is done; if it still shows pairing, try Resume again. '
      'Nothing was repeated automatically.';

  /// Steps 1-3. True when the laptop is showing a check code.
  ///
  /// [replaceAttemptId] is set only after the user explicitly confirmed
  /// replacing an unfinished pairing. Without it, an unfinished attempt
  /// stops here before a new secret is created.
  static Future<bool> startSecurePairing({String? replaceAttemptId}) async {
    lastPairError = null;
    lastPairInProgress = false;
    lastPairNeedsRestart = false;
    lastPairNeedsRecoveryReplace = false;
    lastPairRecoveryAttemptId = null;

    cancelSecurePairing();

    if (!hasOnlineToken) {
      lastPairError = 'You are not signed in. Sign in, then pair again.';

      return false;
    }

    final accountId = await currentAccountId();

    if (accountId == null || accountId.isEmpty) {
      lastPairError = 'You are not signed in. Sign in, then pair again.';

      return false;
    }

    if (replaceAttemptId == null) {
      final pending = await _fetchPendingRecovery();

      if (pending != null && pending.pending) {
        lastPairNeedsRecoveryReplace = true;
        lastPairRecoveryAttemptId = pending.attemptId;
        lastPairError = 'A pairing did not finish. Resume it, or confirm '
            'replacing it with a new pairing.';

        return false;
      }

      _pairReplaceAttemptId = null;

      // A definitive "no pending attempt" makes an old draft stale. A
      // read failure (null) keeps the draft, so a retry reuses the same
      // secret instead of silently abandoning it.
      if (pending != null) {
        await PairingRecovery.clear(accountId);
      }
    } else {
      _pairReplaceAttemptId = replaceAttemptId;

      // Deliberate replacement, but the draft is NOT cleared here.
      //
      // The account identifies this phone by the draft's phone id
      // (`phone_device_id`), for the existence lookup and for the row
      // the interrupted pairing created. Clearing the draft before the
      // replacement is confirmed minted a NEW phone id, so a lookup
      // then asked about an identity the account has no row for while
      // the real interrupted attempt sat under the old one - observed
      // on the device as a lookup with `phone_device_id=7e7a5b5a...`
      // against a row carrying `60684bed...` (Package D section 4 F).
      // That is how a genuine pending attempt becomes invisible and
      // the Resume prompt disappears.
      //
      // Keeping the draft leaves exactly one pending attempt per phone
      // identity: the account cancels the old attempt and creates the
      // new one in the same transaction when the replacement reaches
      // it. If the replacement never arrives, the old attempt is still
      // pending and this draft still matches it, so Resume keeps
      // working instead of stranding a live attempt on the account.
      // The 24h draft window (and a confirmed account-side 'no attempt')
      // are what retire an identity, never this path.
    }

    final draft = await PairingRecovery.ensureDraft(accountId);

    if (draft == null) {
      lastPairError = 'This phone could not save the pairing record '
          'securely, so pairing was not started. Check the phone’s '
          'storage and try again.';

      return false;
    }

    final seen = <String, Set<String>>{};

    final client = IOClient(LaptopTrust.clientRecordingInto(seen));

    try {
      final base = await _findSecureLaptop(client);

      if (base == null) {
        lastPairError = 'Could not find your laptop. Make sure My Cloud '
            'Server is running and up to date, and that this phone is on '
            'the same Wi-Fi network.';

        return false;
      }

      final host = Uri.parse(base).host;

      final startRes = await client
          .post(
            Uri.parse('$base/api/v1/system/pair/start'),
            headers: {'Content-Type': 'application/json'},
            body: '{}',
          )
          .timeout(const Duration(seconds: 10));

      if (startRes.statusCode != 200) {
        lastPairError = _pairErrorMessage(startRes);

        // Package B/C: a laptop-wide transaction may reject /pair/start
        // with the same busy code. Present it as busy, not as a generic
        // failure, and leave the user a safe exit.
        if (_pairErrorCode(startRes) == 'pairing_in_progress') {
          lastPairInProgress = true;
        }

        return false;
      }

      final start = jsonDecode(startRes.body);

      final sessionId = start is Map ? start['session_id'] : null;
      final certSha = start is Map ? start['cert_sha256'] : null;
      final commitment = start is Map ? start['commitment'] : null;

      if (sessionId is! String ||
          certSha is! String ||
          commitment is! String ||
          !LaptopTrust.isHex(certSha, 32) ||
          !LaptopTrust.isHex(commitment, 32)) {
        lastPairError = 'Your laptop sent an unexpected reply. Update My '
            'Cloud Server, then try again.';

        return false;
      }

      final fingerprint = certSha.toLowerCase();

      if (!_onlySeen(seen, host, fingerprint)) {
        lastPairError = _pairIdentityError;

        return false;
      }

      final phoneNonce = LaptopTrust.randomBytes(32);

      final revealRes = await client
          .post(
            Uri.parse('$base/api/v1/system/pair/reveal'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'session_id': sessionId,
              'phone_nonce': LaptopTrust.bytesToHex(phoneNonce),
            }),
          )
          .timeout(const Duration(seconds: 10));

      if (revealRes.statusCode != 200) {
        lastPairError = _pairErrorMessage(revealRes);

        return false;
      }

      final reveal = jsonDecode(revealRes.body);

      final laptopNonceHex = reveal is Map ? reveal['laptop_nonce'] : null;

      if (laptopNonceHex is! String || !LaptopTrust.isHex(laptopNonceHex, 32)) {
        lastPairError = _pairIdentityError;

        return false;
      }

      final fpBytes = LaptopTrust.hexToBytes(fingerprint);
      final laptopNonce = LaptopTrust.hexToBytes(laptopNonceHex);

      final expectedCommitment = sha256.convert(<int>[
        ...utf8.encode(_pairCommitLabel),
        ...fpBytes,
        ...laptopNonce,
      ]).toString();

      // The laptop's value must be the one it committed to before it
      // saw ours, and the certificate must not have changed.
      if (expectedCommitment != commitment.toLowerCase() ||
          !_onlySeen(seen, host, fingerprint)) {
        lastPairError = _pairIdentityError;

        return false;
      }

      final digest = sha256.convert(<int>[
        ...utf8.encode(_pairCodeLabel),
        ...fpBytes,
        ...laptopNonce,
        ...phoneNonce,
      ]).bytes;

      final value = ((digest[0] << 24) |
              (digest[1] << 16) |
              (digest[2] << 8) |
              digest[3]) %
          1000000;

      _pairBase = base;
      _pairSessionId = sessionId;
      _pairFingerprint = fingerprint;
      _pairExpectedCode = value.toString().padLeft(6, '0');

      return true;
    } catch (e) {
      lastPairError = _pairUnreachableError;

      AppLog.e('ApiService', 'Secure pairing start failed', error: e);

      return false;
    } finally {
      client.close();
    }
  }

  /// Step 4. [typedCode] is the code the user read on the laptop.
  static Future<bool> finishSecurePairing(
    String typedCode, {
    String? replaceAttemptId,
  }) async {
    lastPairError = null;
    lastPairInProgress = false;
    lastPairNeedsRestart = false;
    lastPairNeedsRecoveryReplace = false;

    final base = _pairBase;
    final sessionId = _pairSessionId;
    final fingerprint = _pairFingerprint;
    final expected = _pairExpectedCode;

    if (base == null ||
        sessionId == null ||
        fingerprint == null ||
        expected == null) {
      lastPairError = 'Start pairing again.';
      lastPairNeedsRestart = true;

      return false;
    }

    if (!hasOnlineToken) {
      lastPairError = 'You are not signed in. Sign in, then pair again.';

      return false;
    }

    final code = typedCode.trim();

    // Checked on this phone: a code that does not match never leaves
    // it, and neither does the sign-in.
    if (code != expected) {
      _pairMismatches++;

      if (_pairMismatches >= 3) {
        cancelSecurePairing();

        lastPairNeedsRestart = true;
        lastPairError = 'The code still does not match, so pairing was '
            'stopped. If your laptop really shows a different code, '
            'someone may be interfering with this Wi-Fi network. Do not '
            'pair here.';
      } else {
        lastPairError = 'That code does not match. Check the code on your '
            'laptop and type it again.';
      }

      return false;
    }

    final accountId = await currentAccountId();

    if (accountId == null || accountId.isEmpty) {
      lastPairError = 'You are not signed in. Sign in, then pair again.';

      return false;
    }

    final draft = await PairingRecovery.ensureDraft(accountId);

    if (draft == null) {
      lastPairError = 'This phone could not save the pairing record '
          'securely, so nothing was sent to your laptop.';

      return false;
    }

    // The pending pin is saved only now: after the commitment check and
    // the typed-code match, immediately before /pair. A failure here
    // means the phone would be unable to Resume, so pairing stops.
    if (!await PairingRecovery.savePendingPin(accountId, fingerprint, base)) {
      lastPairError = 'This phone could not save your laptop’s identity '
          'securely, so pairing was not started.';

      return false;
    }

    final replaceId = replaceAttemptId ?? _pairReplaceAttemptId;

    final client = _pairingClientForTesting ??
        IOClient(LaptopTrust.clientPinnedTo(fingerprint));

    try {
      final res = await client
          .post(
            Uri.parse('$base/api/v1/system/pair'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'session_id': sessionId,
              'pairing_code': code,
              'user_token': _onlineToken,
              'recovery': {
                'attempt_secret': draft.secret,
                'phone_device_id': draft.phoneId,
                if (replaceId != null) 'replace_attempt_id': replaceId,
              },
            }),
          )
          .timeout(_pairingSubmitTimeout);

      // The reply carries the session, so only the status is logged.
      if (kDebugMode) {
        print('PAIR STATUS: ${res.statusCode}');
      }

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);

        final localToken = data is Map ? data['local_token'] : null;
        final echoed = data is Map ? data['cert_sha256'] : null;

        if (localToken == null || localToken.toString().isEmpty) {
          cancelSecurePairing();
          lastPairNeedsRestart = true;
          lastPairError =
              'The laptop did not return a session. Please try again.';

          return false;
        }

        if (echoed is String && echoed.toLowerCase() != fingerprint) {
          cancelSecurePairing();
          lastPairNeedsRestart = true;
          lastPairError = _pairIdentityError;

          return false;
        }

        if (!await LaptopTrust.savePin(fingerprint)) {
          cancelSecurePairing();
          lastPairNeedsRestart = true;
          lastPairError = "This phone could not save the laptop's "
              'identity. Please try again.';

          return false;
        }

        _localToken = localToken.toString();

        await _writeSecure(_secureLocalToken, _localToken!);

        _localAddress = base;

        await _saveLocalAddress(base);

        _baseUrl = base;
        _setConnectionMode('local');
        _markMethodConnected('local');
        notificationConnectionChecks.value++;

        // S9/Phase 1: a NEW laptop identity was just trusted and saved
        // as the pin. Drop every pooled socket opened before this pin
        // existed so nothing from an untrusted attempt is reused
        // (PERFORMANCE_REVIEW 8.5.5).
        HttpPool.invalidate();

        // F5: this phone could not talk to the laptop before; the tab
        // screens should now load their data.
        connectionRestored.value = false;
        connectionRestored.value = true;

        // Remember which laptop this account is paired to, so relay
        // setup always targets the correct device id.
        final pairedAccountId = await ApiService.currentAccountId();
        if (pairedAccountId != null && pairedAccountId.isNotEmpty) {
          final deviceId = data is Map ? data['device_id'] : null;
          if (deviceId is String && deviceId.isNotEmpty) {
            await PairedLaptopDeviceId.save(pairedAccountId, deviceId);
          }
        }

        await PairingRecovery.clear(accountId);
        _pairReplaceAttemptId = null;

        cancelSecurePairing();

        return true;
      }

      lastPairError = _pairErrorMessage(res);

      final errorCode = _pairErrorCode(res);

      // Recovery refusals are not "this laptop was removed". They must
      // never trigger the reactivation prompt or a blind retry.
      if (errorCode != null && errorCode.startsWith('recovery_')) {
        await _handlePairRecoveryRefusal(errorCode, accountId);

        return false;
      }

      // Package B: `pairing_in_progress` is an honest busy state. Stop
      // without Reactivate, without a second request, and without
      // offering the now-stale code again.
      if (errorCode == 'pairing_in_progress') {
        lastPairInProgress = true;
        cancelSecurePairing();

        return false;
      }

      // Package B: restart only on known terminal codes. A bare or
      // unknown 409 must make no state claim at all — it is not
      // removal, so it must never open the reactivation path.
      if (errorCode == 'pairing_session_ended' ||
          errorCode == 'pairing_locked' ||
          errorCode == 'pairing_code_changed' ||
          errorCode == 'pairing_code_invalid' ||
          errorCode == 'app_update_required' ||
          errorCode == 'device_registered_to_other_account' ||
          (res.statusCode == 400 && errorCode == null)) {
        cancelSecurePairing();
        lastPairNeedsRestart = true;
      }

      return false;
    } catch (e) {
      // A cut-off is an unknown outcome, not a failure. The earlier
      // /pair/start on this same pinned connection already proved the
      // laptop is reachable, so "could not reach your laptop" would be a
      // claim the trace disproves.
      lastPairError = e is TimeoutException
          ? _pairSubmitTimeoutError
          : _pairUnreachableError;

      AppLog.e('ApiService', 'Secure pairing failed', error: e);

      return false;
    } finally {
      client.close();
    }
  }

  // ------------------------------------------------------------
  // RESUME PAIRING RECOVERY (Recovery Step 5, Option A)
  // ------------------------------------------------------------
  //
  // The account is authoritative. The phone's draft supplies the
  // secret, the pending certificate pin, and the opaque id the account
  // knows. Resume is explicit: it issues a one-time ticket, finds the
  // laptop through a pinned, read-only locator, and delivers the ticket
  // over that pinned LAN connection. Nothing here retries a
  // state-changing call automatically.

  // How long one account-side recovery call may take.
  //
  // Chosen from measurement, not preference: the recovery claim handler
  // waits on the account row under a bounded lock_timeout of 5s, and a
  // contended create on PostgreSQL 17.12 measured 6.6-8.8s end to end
  // (staging/evidence/pkgd_lock_contention.txt). The previous 10s left
  // barely one second of margin over that worst case, so a legitimate
  // contended claim was cut off on the phone *while the server was still
  // writing intent*. A cut-off is an unknown outcome, not a failure
  // (Decisions 22 and 23), so the bound has to clear the work it is
  // bounding rather than interrupt it. 30s is 3.4x the measured worst
  // case and still well under the 24h attempt TTL.
  static const Duration _recoveryTimeout = Duration(seconds: 30);

  static bool lastCancelEndedAccountAttempt = false;

  static Future<http.Response?> _recoverySend(
    Future<http.Response> Function(String token) send,
  ) async {
    var token = _onlineToken;

    if (token == null || token.isEmpty) return null;

    var res = await send(token).timeout(_recoveryTimeout);

    if (res.statusCode == 401 && await refreshPhoneAccessToken()) {
      token = _onlineToken;

      if (token == null || token.isEmpty) return res;

      res = await send(token).timeout(_recoveryTimeout);
    }

    return res;
  }

  static String? _recoveryCode(http.Response res) {
    try {
      final body = jsonDecode(res.body);

      if (body is Map) {
        final detail = body['detail'];

        if (detail is Map && detail['code'] is String) {
          return detail['code'] as String;
        }
      }
    } catch (_) {
      // Not a coded response.
    }

    return null;
  }

  /// Read-only existence check. Null means the account could not be
  /// asked; that is NOT the same as "no attempt".
  static Future<RecoveryAccountStatus?> _fetchPendingRecovery({
    String? phoneId,
  }) async {
    var id = phoneId;

    if (id == null) {
      final accountId = await currentAccountId();

      if (accountId == null) return null;

      final draft = await PairingRecovery.readDraft(accountId);

      if (draft == null) return null;

      id = draft.phoneId;
    }

    try {
      final uri = Uri.parse(
        '$onlineBaseUrl/api/v1/recovery/attempts/current',
      ).replace(queryParameters: {'phone_device_id': id});

      final res = await _recoverySend(
        (token) => http.get(
          uri,
          headers: {'Authorization': 'Bearer $token'},
        ),
      );

      if (res == null || res.statusCode != 200) return null;

      final data = jsonDecode(res.body);

      if (data is! Map) return null;

      final attemptId = data['attempt_id'];

      if (data['state'] == 'none' || attemptId == null) {
        return const RecoveryAccountStatus();
      }

      return RecoveryAccountStatus(
        attemptId: attemptId.toString(),
        expiresAt: DateTime.tryParse('${data['expires_at']}'),
      );
    } catch (e) {
      AppLog.e('ApiService', 'Recovery status check failed', error: e);

      return null;
    }
  }

  static Future<ApiResult<RecoveryTicket>> _requestRecoveryTicket(
    PairingRecoveryDraft draft,
    String attemptId,
  ) async {
    try {
      final uri = Uri.parse(
        '$onlineBaseUrl/api/v1/recovery/attempts/$attemptId/resume',
      );

      final res = await _recoverySend(
        (token) => http.post(
          uri,
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer $token',
          },
          body: jsonEncode({
            'phone_device_id': draft.phoneId,
            'phone_secret': draft.secret,
          }),
        ),
      );

      if (res == null) {
        return ApiResult.error(
          FailureKind.unauthorized,
          'You are not signed in. Sign in, then try Resume again.',
        );
      }

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final ticket = data is Map ? data['ticket'] : null;

        if (ticket is! String || ticket.isEmpty) {
          return ApiResult.error(
            FailureKind.malformedResponse,
            'Your account sent an unexpected reply. Try Resume again.',
          );
        }

        return ApiResult.success(RecoveryTicket(
          ticket,
          DateTime.tryParse('${data['expires_at']}'),
        ));
      }

      final failure = ApiFailure(
        kind: failureKindForStatus(res.statusCode),
        message: _pairErrorMessage(res),
        scope: ApiScope.online,
        statusCode: res.statusCode,
        code: _recoveryCode(res),
      );

      return ApiResult.failure(failure);
    } catch (e) {
      AppLog.e('ApiService', 'Recovery ticket request failed', error: e);

      // A timeout is not a reachability answer (Decisions 22 and 23).
      // The claim runs inside the recovery lock, so a request abandoned
      // at _recoveryTimeout may already have recorded the ticket on the
      // account. Calling that "could not be reached" would state a
      // finished, definite thing about an unfinished, unknown one, and
      // the natural next action - retry - would collide with the
      // duplicate-attempt guard the account already holds.
      if (e is TimeoutException) {
        return ApiResult.error(
          FailureKind.unknown,
          'Your account did not reply in time, so it is not known '
          'whether the unfinished pairing is still open. Nothing has '
          'been paired again. Try Resume again.',
        );
      }

      return ApiResult.error(
        FailureKind.unreachable,
        'Your account could not be reached. Check your internet '
        'connection, then try Resume again.',
      );
    }
  }

  /// Applies a /pair recovery refusal without pretending it succeeded.
  static Future<void> _handlePairRecoveryRefusal(
    String code,
    String accountId,
  ) async {
    switch (code) {
      case 'recovery_secret_mismatch':
      case 'recovery_phone_mismatch':
        await PairingRecovery.clear(accountId);
        lastPairNeedsRestart = true;
        lastPairError = 'The pairing record on this phone does not match '
            'the unfinished pairing. Start a new pairing.';
        break;
      case 'recovery_attempt_pending':
      case 'recovery_already_started':
        final pending = await _fetchPendingRecovery();
        lastPairNeedsRecoveryReplace =
            pending != null && pending.pending;
        lastPairRecoveryAttemptId = pending?.attemptId;
        lastPairNeedsRestart = true;
        lastPairError = 'Pairing did not finish. Tap Resume pairing to '
            'continue, or cancel that pairing before starting a new one.';
        break;
      case 'recovery_superseded':
        lastPairNeedsRestart = true;
        lastPairError = 'A newer session replaced this pairing, so it was '
            'not continued. Start a new pairing.';
        break;
      case 'recovery_unsupported':
        lastPairNeedsRestart = true;
        lastPairError = 'This laptop’s pairing recovery is not supported. '
            'Update My Cloud Server and try again.';
        break;
      default:
        lastPairNeedsRestart = true;
        lastPairError = 'Pairing recovery could not be confirmed, so nothing '
            'else was done. Open Pair Your Laptop and tap Resume pairing.';
    }
  }

  /// Read-only existence check used by the pairing screen and the
  /// app-start prompt. It never starts, resumes or ends an attempt.
  ///
  /// A null result means the account could not be asked, which is NOT
  /// the same as "no attempt": the normal prompt is kept either way.
  static Future<bool> checkPendingRecovery() async {
    lastPairRecoveryExpired = false;

    if (!hasOnlineToken) return false;

    final status = await _fetchPendingRecovery();

    lastPairRecoveryAttemptId = status?.attemptId;

    if (status == null || status.pending) {
      return status != null && status.pending;
    }

    // The account answered that nothing is pending. A draft still on
    // this phone belongs to an attempt that has ended, so it is dropped
    // now rather than left to fail its own "already ended" Resume the
    // next time the user tries. The user is told, not left guessing.
    final accountId = await currentAccountId();

    if (accountId == null ||
        accountId.isEmpty ||
        await PairingRecovery.readDraft(accountId) == null) {
      return false;
    }

    await PairingRecovery.clear(accountId);

    lastPairRecoveryExpired = true;

    return false;
  }

  /// Explicit Resume. Returns true only after the laptop delivered a
  /// new local session over the pinned LAN connection.
  static Future<bool> resumeSecurePairing() async {
    lastPairError = null;
    lastPairNeedsRestart = false;
    lastPairInProgress = false;
    lastPairNeedsRecoveryReplace = false;

    if (!hasOnlineToken) {
      lastPairError = 'You are not signed in. Sign in, then try Resume again.';

      return false;
    }

    final accountId = await currentAccountId();

    if (accountId == null || accountId.isEmpty) {
      lastPairError = 'You are not signed in. Sign in, then try Resume again.';

      return false;
    }

    final draft = await PairingRecovery.readDraft(accountId);

    if (draft == null || draft.pendingPin == null) {
      if (draft != null) await PairingRecovery.clear(accountId);

      lastPairError = 'This phone no longer has the record needed to '
          'resume that pairing. Pair with your laptop again.';

      return false;
    }

    final status = await _fetchPendingRecovery(phoneId: draft.phoneId);

    if (status == null) {
      lastPairError = 'Your account could not be reached, so Resume did '
          'not start. Check your internet connection and try again.';

      return false;
    }

    if (!status.pending) {
      await PairingRecovery.clear(accountId);
      lastPairError = 'That pairing has already ended. Pair with your '
          'laptop again.';

      return false;
    }

    final ticketResult = await _requestRecoveryTicket(
      draft,
      status.attemptId!,
    );

    if (ticketResult.isFailure) {
      final failure = ticketResult.failure!;
      final code = failure.code;

      if (code == 'recovery_secret_mismatch' ||
          code == 'recovery_phone_mismatch' ||
          failure.statusCode == 410) {
        await PairingRecovery.clear(accountId);
        lastPairNeedsRestart = true;
        lastPairError = 'That pairing can no longer be resumed. Pair with '
            'your laptop again.';
      } else if (code == 'recovery_already_running') {
        lastPairError = 'Resume is already in progress. Wait a moment, then '
            'try again.';
      } else {
        lastPairError = failure.message;
      }

      return false;
    }

    final location = await PairingRecovery.locateLaptop(
      pin: draft.pendingPin!,
      savedAddress: draft.pendingAddress,
    );

    if (!location.found) {
      lastPairError = location.tooLarge
          ? 'This network is too large to search safely, so your laptop '
              'could not be located. Connect the phone and laptop to the '
              'same smaller network and try Resume again.'
          : 'Could not find your laptop. Make sure My Cloud Server is '
              'running and this phone is on the same Wi-Fi network. Your '
              'unfinished pairing has not been changed.';

      return false;
    }

    final base = location.base!;
    final pin = draft.pendingPin!;
    final client = _resumeClientForTesting ??
        IOClient(LaptopTrust.clientPinnedTo(pin));

    try {
      final res = await client
          .post(
            Uri.parse('$base/api/v1/system/pair/resume'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'attempt_id': status.attemptId,
              'ticket': ticketResult.data!.ticket,
              'user_token': _onlineToken,
            }),
          )
          // 120s, not 30s: this is not one call but the laptop's whole
          // recovery chain (register the device, resolve the user, end
          // the account's other laptop sessions, refresh tokens, mint
          // the local session), and each of those can itself wait out
          // the 5s recovery lock. Cutting the phone off at 30s while
          // the laptop is mid-chain would turn an unknown outcome into
          // a reported failure after the old sessions were already
          // revoked - the E-4 hazard. A user-visible 120s ceiling with
          // an honest "not known" message is the safer failure mode.
          .timeout(const Duration(seconds: 120));

      if (res.statusCode != 200) {
        final code = _recoveryCode(res);

        lastPairError = code == 'recovery_unknown'
            ? 'The laptop could not confirm whether Resume finished, so '
                'nothing else was done. Check the laptop and try Resume '
                'again.'
            : _pairErrorMessage(res);

        return false;
      }

      final data = jsonDecode(res.body);
      final localToken = data is Map ? data['local_token'] : null;
      final echoed = data is Map ? data['cert_sha256'] : null;

      if (localToken == null || localToken.toString().isEmpty) {
        lastPairError = 'The laptop did not return a session. Try Resume '
            'again.';

        return false;
      }

      if (echoed is String && echoed.toLowerCase() != pin) {
        lastPairError = _pairIdentityError;

        return false;
      }

      if (!await LaptopTrust.savePin(pin)) {
        lastPairError = 'This phone could not save the laptop’s identity.';

        return false;
      }

      _localToken = localToken.toString();

      await _writeSecure(_secureLocalToken, _localToken!);

      _localAddress = base;

      await _saveLocalAddress(base);

      _baseUrl = base;
      _setConnectionMode('local');
      _markMethodConnected('local');
      notificationConnectionChecks.value++;

      HttpPool.invalidate();

      connectionRestored.value = false;
      connectionRestored.value = true;

      final deviceId = data is Map ? data['device_id'] : null;

      if (deviceId is String && deviceId.isNotEmpty) {
        await PairedLaptopDeviceId.save(accountId, deviceId);
      }

      await PairingRecovery.clear(accountId);

      cancelSecurePairing();

      return true;
    } catch (e) {
      if (e is TimeoutException) {
        lastPairError = _pairResumeUnknownError;
      } else {
        lastPairError = _pairUnreachableError;
      }

      AppLog.e('ApiService', 'Resume pairing failed', error: e);

      return false;
    } finally {
      client.close();
    }
  }

  /// Deliberate cancellation. The account attempt is ended when it can
  /// be reached; otherwise the local draft is still cleared, and the
  /// user is told the account copy will expire rather than that it was
  /// cancelled.
  static Future<bool> cancelPendingRecovery() async {
    lastPairError = null;
    lastCancelEndedAccountAttempt = false;

    final accountId = await currentAccountId();

    if (accountId == null || accountId.isEmpty) {
      lastPairError = 'You are not signed in. Sign in, then try again.';

      return false;
    }

    final draft = await PairingRecovery.readDraft(accountId);

    if (draft == null) {
      lastCancelEndedAccountAttempt = true;

      return true;
    }

    final status = await _fetchPendingRecovery(phoneId: draft.phoneId);

    if (status == null) {
      await PairingRecovery.clear(accountId);
      lastPairError = 'The unfinished pairing could not be ended because '
          'your account could not be reached. It will expire on its own.';

      return false;
    }

    if (!status.pending) {
      await PairingRecovery.clear(accountId);
      lastCancelEndedAccountAttempt = true;

      return true;
    }

    try {
      final uri = Uri.parse(
        '$onlineBaseUrl/api/v1/recovery/attempts/${status.attemptId}/cancel',
      );

      final res = await _recoverySend(
        (token) => http.post(
          uri,
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer $token',
          },
          body: jsonEncode({
            'phone_device_id': draft.phoneId,
            'phone_secret': draft.secret,
          }),
        ),
      );

      if (res == null) {
        lastPairError = 'You are not signed in. Sign in, then try again.';

        return false;
      }

      if (res.statusCode == 200 || res.statusCode == 404 || res.statusCode == 410) {
        await PairingRecovery.clear(accountId);
        lastCancelEndedAccountAttempt = true;

        return true;
      }

      lastPairError = _pairErrorMessage(res);

      return false;
    } catch (e) {
      AppLog.e('ApiService', 'Recovery cancellation failed', error: e);

      // The user deliberately abandoned this draft. Clear the local
      // copy, but do not claim the account attempt ended.
      await PairingRecovery.clear(accountId);
      lastPairError = 'The unfinished pairing could not be ended because '
          'your account could not be reached. It will expire on its own.';

      return false;
    }
  }

  // ------------------------------------------------------------
  // TYPED FILE-OPERATION VARIANTS (additive - P4 #12 / alternative E)
  // ------------------------------------------------------------
  //
  // These do NOT replace the bool-returning methods above; those are
  // unchanged and every existing caller keeps working. The *Typed
  // variants exist so a caller that wants a precise reason can get the
  // real HTTP status and the server's safe `detail` message instead of
  // a bare `false`.
  //
  // The request logic is intentionally duplicated from the existing
  // methods rather than shared: reusing them would mean editing working
  // code, which this change deliberately avoids. Keep the two in step
  // if the endpoints ever change.

  /// Pumps a finalised multipart body into [request], counting bytes and
  /// honouring cancellation. Returns true if it stopped early because
  /// [isCancelled] went true. Always closes the sink.
  static Future<bool> _pumpUploadBody({
    required http.StreamedRequest request,
    required Stream<List<int>> body,
    required int totalBytes,
    int initialSent = 0,
    void Function(double)? onProgress,
    bool Function()? isCancelled,
  }) async {
    var sent = 0;
    var cancelled = false;

    // F2, upload path: the pump must not hang forever on a connection
    // that stops moving, but a fixed timeout on send() cannot be used -
    // the laptop replies only after the WHOLE body has arrived, so any
    // send() cap would kill legitimate large uploads on slow Wi-Fi.
    // Instead the stall clock resets on every chunk: a transfer that is
    // still flowing runs for as long as it needs, and a dead one is
    // aborted after 90 s without data (the sink close below makes the
    // request fail, so the laptop writes nothing).
    try {
      await for (final chunk in body.timeout(const Duration(seconds: 90))) {
        if (isCancelled != null && isCancelled()) {
          cancelled = true;
          break;
        }

        request.sink.add(chunk);
        sent += chunk.length;

        if (onProgress != null && totalBytes > 0) {
          onProgress((initialSent + sent) / totalBytes);
        }
      }
    } finally {
      // Closing a short body makes the request fail, which is exactly
      // what cancellation should do: the laptop never sees a complete
      // upload, so it writes nothing.
      request.sink.close();
    }

    return cancelled;
  }

  /// Files at or above this size use the resumable session flow
  /// (RELAY_UPLOAD_RESUME_REPORT.md, U1-plain). A relay session that
  /// closes mid-body then resumes silently from the laptop's durable
  /// offset instead of restarting from zero. Smaller uploads keep the
  /// one-shot multipart request, which is already cheap and atomic.
  static const int _resumableUploadThresholdBytes = 8 * 1024 * 1024;

  static const String _uploadTokenHeader = 'x-jcloud-upload-token';

  /// Resumable upload through /api/v1/files/upload/session.
  ///
  /// Session first (filename + size), then raw-body PUTs carrying the
  /// token. After a drop the laptop is asked how many bytes it durably
  /// holds and the upload continues from that offset — the phone never
  /// picks the offset itself, because bytes in flight when the relay
  /// closed the session were never written.
  static Future<UploadResult> _uploadFileResumable({
    required File file,
    String? destinationDirectory,
    void Function(double)? onProgress,
    bool Function()? isCancelled,
  }) async {
    const UploadResult cancelledResult = UploadResult(
      success: false,
      statusCode: null,
      message: 'Upload cancelled.',
    );
    const UploadResult expiredResult = UploadResult(
      success: false,
      statusCode: 401,
      message: 'Your session has expired. Please log in again.',
    );
    const UploadResult unreachableResult = UploadResult(
      success: false,
      statusCode: null,
      message: 'Could not reach your laptop. Please try again.',
    );
    const String invalidSessionCode = 'upload_session_invalid';

    final int totalBytes = await file.length();
    final String filename = file.path.split(RegExp(r'[\\/]')).last;

    // A relay drop costs one attempt but not the transfer: the laptop
    // reports the durable offset, and an attempt that advanced it is
    // free. Only consecutive attempts that made no progress exhaust the
    // budget, so a 50 MB upload can span several sessions
    // (RELAY_TRANSFER_STABILITY_FINDINGS.md).
    const maxAttempts = 60;
    const maxNoProgressAttempts = 5;

    final client = http.Client();
    String? token;
    var offset = 0;
    var zeroRestarts = 0;
    var attempts = 0;
    var noProgress = 0;
    var lastOffset = 0;

    bool exhausted() =>
        attempts >= maxAttempts || noProgress >= maxNoProgressAttempts;

    void recordFailure() {
      if (offset > lastOffset) {
        lastOffset = offset;
        noProgress = 0;
      } else {
        noProgress++;
      }
    }

    Uri sessionUri() => Uri.parse('$_baseUrl/api/v1/files/upload/session');

    UploadResult failureFrom(http.Response response) => UploadResult(
          success: false,
          statusCode: response.statusCode,
          message: _safeDetail(response.body, fallback: 'Upload failed'),
        );

    Map<String, dynamic> jsonMap(String body) {
      try {
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) return decoded;
      } catch (_) {
        // Not JSON: an empty map lets the caller fall back to headers.
      }
      return const {};
    }

    // P0-2: see downloadFileStreamed - a running transfer must not be
    // reclassified as an offline laptop because a probe timed out.
    beginLaptopTransfer();

    try {
      while (true) {
        if (exhausted()) break;
        attempts++;

        if (isCancelled != null && isCancelled()) {
          return cancelledResult;
        }

        if (attempts > 1) {
          // The proxy that served the previous attempt may be closed
          // (relay session drop); re-establish the transport so the
          // retry uses the CURRENT base URL — the proxy port can change.
          await _reestablishRelayBaseUrl();
        }

        final String? activeToken = token;

        if (activeToken == null || activeToken.isEmpty) {
          // ---------------------------------------------- open a session
          http.Response created;
          try {
            created = await client
                .post(
                  sessionUri(),
                  headers: _authHeaders(),
                  body: jsonEncode({
                    'filename': filename,
                    'destination_directory': destinationDirectory,
                    'size': totalBytes,
                  }),
                )
                .timeout(const Duration(seconds: 30));
          } catch (e) {
            recordFailure();
            if (!exhausted()) {
              await Future.delayed(Duration(milliseconds: 300 * attempts));
              continue;
            }
            return unreachableResult;
          }

          if (created.statusCode == 401) {
            final renewed = await _handleUnauthorized();
            if (!renewed) return expiredResult;
            continue;
          }

          if (created.statusCode != 200) {
            return failureFrom(created);
          }

          // P0-2: the laptop answered, so it is alive.
          noteLaptopPayload();

          final map = jsonMap(created.body);
          final String createdToken =
              (map['token'] as String?) ??
                  created.headers[_uploadTokenHeader] ??
                  '';
          if (createdToken.isEmpty) {
            return failureFrom(created);
          }
          token = createdToken;
          final createdOffset = map['offset'];
          offset = createdOffset is int ? createdOffset : 0;
        } else {
          // ------------------------------------------ probe the offset
          // Only the laptop's answer is trusted after a drop: the bytes
          // it durably holds may be fewer than we sent.
          http.Response probe;
          try {
            probe = await client
                .get(
                  sessionUri(),
                  headers: {
                    ..._authHeaders(),
                    _uploadTokenHeader: activeToken,
                  },
                )
                .timeout(const Duration(seconds: 30));
          } catch (e) {
            recordFailure();
            if (!exhausted()) {
              await Future.delayed(Duration(milliseconds: 300 * attempts));
              continue;
            }
            return unreachableResult;
          }

          if (probe.statusCode == 401) {
            final renewed = await _handleUnauthorized();
            if (!renewed) return expiredResult;
            continue;
          }

          if (probe.statusCode == 403 &&
              _errorCode(probe) == invalidSessionCode) {
            // Session unknown/expired (e.g. the laptop restarted): start
            // over once. Uploads cost nothing until they commit.
            if (zeroRestarts >= 1) return failureFrom(probe);
            zeroRestarts++;
            token = null;
            offset = 0;
            continue;
          }

          if (probe.statusCode != 200) {
            return failureFrom(probe);
          }

          noteLaptopPayload();

          final map = jsonMap(probe.body);
          final probedOffset = map['offset'];
          offset = probedOffset is int ? probedOffset : 0;
          token = (probe.headers[_uploadTokenHeader] ??
                  map['token'] as String?) ??
              token;
        }

        // ---------------------------------------------- send the rest
        final putToken = token ?? '';
        if (putToken.isEmpty) return unreachableResult;

        final request = http.StreamedRequest('PUT', sessionUri());
        request.headers.addAll(_authHeaders());
        request.headers['Content-Type'] = 'application/octet-stream';
        request.headers[_uploadTokenHeader] = putToken;
        request.contentLength = totalBytes - offset;

        final pump = _pumpUploadBody(
          request: request,
          body: file.openRead(offset),
          totalBytes: totalBytes,
          initialSent: offset,
          onProgress: onProgress,
          isCancelled: isCancelled,
        );

        http.StreamedResponse streamed;
        try {
          streamed = await client.send(request);
        } catch (e) {
          final stoppedEarly = await pump.catchError((Object _) => true);
          if (stoppedEarly || (isCancelled != null && isCancelled())) {
            return cancelledResult;
          }
          // Relay session closed mid-body: the token still names the
          // temp file, so the next attempt probes and continues.
          if (kDebugMode) {
            print('ApiService: resumable upload interrupted at byte '
                '$offset -> $e');
          }
          recordFailure();
          if (!exhausted()) {
            await Future.delayed(Duration(milliseconds: 300 * attempts));
            continue;
          }
          return unreachableResult;
        }

        final stoppedEarly = await pump.catchError((Object _) => true);
        if (stoppedEarly || (isCancelled != null && isCancelled())) {
          return cancelledResult;
        }

        final response = await http.Response.fromStream(streamed);

        // Any answer to the upload body is proof the laptop is alive.
        noteLaptopPayload();

        if (response.statusCode == 401) {
          final renewed = await _handleUnauthorized();
          if (!renewed) return expiredResult;
          continue;
        }

        if (response.statusCode == 200) {
          final map = jsonMap(response.body);

          if (map['status'] == 'success') {
            onProgress?.call(1.0);
            final String? notice = _uploadNotice(response.body);
            return UploadResult(
              success: true,
              statusCode: 200,
              message: notice ?? 'File uploaded successfully.',
              notice: notice,
            );
          }

          // Clean EOF but short of the declared size: the laptop keeps
          // the temp, so continue from the offset it reports.
          final responseOffset = map['offset'];
          offset = responseOffset is int ? responseOffset : offset;
          token = (response.headers[_uploadTokenHeader] ??
                  map['token'] as String?) ??
              token;
          recordFailure();
          if (!exhausted()) {
            await Future.delayed(Duration(milliseconds: 300 * attempts));
            continue;
          }
          return unreachableResult;
        }

        if (response.statusCode == 403 &&
            _errorCode(response) == invalidSessionCode) {
          if (zeroRestarts >= 1 || exhausted()) return failureFrom(response);
          zeroRestarts++;
          token = null;
          offset = 0;
          noProgress++;
          lastOffset = 0;
          continue;
        }

        return failureFrom(response);
      }

      return unreachableResult;
    } catch (e) {
      if (isCancelled != null && isCancelled()) {
        return cancelledResult;
      }
      if (kDebugMode) {
        print('ApiService: resumable upload error -> $e');
      }
      return unreachableResult;
    } finally {
      endLaptopTransfer();
      client.close();
    }
  }

  /// Typed upload. Same request as uploadFile(); adds status + reason,
  /// plus live progress and cancellation.
  static Future<UploadResult> uploadFileTyped({
    required File file,
    String? destinationDirectory,
    void Function(double)? onProgress,
    bool Function()? isCancelled,
  }) async {
    const UploadResult cancelledResult = UploadResult(
      success: false,
      statusCode: null,
      message: 'Upload cancelled.',
    );

    // Large uploads go through the resumable session flow (U1-plain):
    // a relay session close mid-body then resumes silently from the
    // laptop's durable offset instead of restarting from zero.
    int fileSize;
    try {
      fileSize = await file.length();
    } catch (_) {
      fileSize = 0;
    }

    if (fileSize >= _resumableUploadThresholdBytes) {
      return _uploadFileResumable(
        file: file,
        destinationDirectory: destinationDirectory,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    }

    final client = http.Client();

    try {
      final uri = Uri.parse(
        '$_baseUrl/api/v1/files/upload',
      ).replace(
        queryParameters: {
          if (destinationDirectory != null && destinationDirectory.isNotEmpty)
            'destination_directory': destinationDirectory,
        },
      );

      // Built only to produce a correct multipart body and its
      // Content-Type boundary; it is never sent directly.
      final multipart = http.MultipartRequest('POST', uri);

      if (_localToken != null && _localToken!.isNotEmpty) {
        multipart.headers['Authorization'] = 'Bearer $_localToken';
      }

      multipart.files.add(
        await http.MultipartFile.fromPath('file', file.path),
      );

      final int totalBytes = multipart.contentLength;
      final Stream<List<int>> body = multipart.finalize();

      final request = http.StreamedRequest('POST', uri);
      request.headers.addAll(multipart.headers);
      request.contentLength = totalBytes;

      // Started, not awaited: send() has to be consuming the sink for
      // the pump to make progress.
      final Future<bool> pump = _pumpUploadBody(
        request: request,
        body: body,
        totalBytes: totalBytes,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );

      http.StreamedResponse streamedResponse;

      try {
        // Deliberately NOT capped with a Duration: the laptop answers
        // only after the full body is uploaded, so capping send() would
        // abort large uploads regardless of link speed. A stalled
        // connection is caught by the pump's per-chunk watchdog above.
        streamedResponse = await client.send(request);
      } catch (e) {
        final stoppedEarly = await pump.catchError((Object _) => true);
        if (stoppedEarly || (isCancelled != null && isCancelled())) {
          return cancelledResult;
        }
        rethrow;
      }

      final stoppedEarly = await pump.catchError((Object _) => true);
      if (stoppedEarly) {
        return cancelledResult;
      }

      http.Response response;
      response = await http.Response.fromStream(streamedResponse);

      if (response.statusCode == 401) {
        // Try to renew local session and retry once
        final renewed = await _handleUnauthorized();
        if (renewed) {
          // Retry the upload - need to recreate the request
          final retryRequest = http.StreamedRequest('POST', uri);
          retryRequest.headers.addAll(multipart.headers);
          retryRequest.contentLength = totalBytes;

          final retryBody = multipart.finalize();
          final retryPump = _pumpUploadBody(
            request: retryRequest,
            body: retryBody,
            totalBytes: totalBytes,
            onProgress: onProgress,
            isCancelled: isCancelled,
          );

          try {
            streamedResponse = await client.send(retryRequest);
          } catch (e) {
            await retryPump.catchError((Object _) => true);
            rethrow;
          }

          await retryPump.catchError((Object _) => true);
          response = await http.Response.fromStream(streamedResponse);
        }
        if (response.statusCode == 401) {
          return UploadResult(
            success: false,
            statusCode: 401,
            message: 'Your session has expired. Please log in again.',
          );
        }
      }

      final ok = response.statusCode == 200 || response.statusCode == 201;

      if (ok && onProgress != null) {
        onProgress(1.0);
      }

      // S6. A laptop running the new server.py may attach a note to a
      // successful upload. An older laptop never does, and then
      // nothing changes.
      final String? notice = ok ? _uploadNotice(response.body) : null;

      return UploadResult(
        success: ok,
        statusCode: response.statusCode,
        message: ok
            ? (notice ?? 'File uploaded successfully.')
            : _safeDetail(
                response.body,
                fallback: 'Upload failed',
              ),
        notice: notice,
      );
    } catch (e) {
      if (isCancelled != null && isCancelled()) {
        return cancelledResult;
      }

      if (kDebugMode) {
        print('ApiService: Typed upload error -> $e');
      }

      return const UploadResult(
        success: false,
        statusCode: null,
        message: 'Could not reach your laptop. Please try again.',
      );
    } finally {
      client.close();
    }
  }

  /// Typed rename. Same request as renameFile(); adds status + reason.
  static Future<FileOpResult> renameFileTyped(
    String oldPath,
    String newName,
  ) async {
    try {
      final res = await _pooled
          .post(
            Uri.parse('$_baseUrl/api/v1/files/rename'),
            headers: _authHeaders(),
            body: jsonEncode({
              'old_path': oldPath,
              'new_name': newName,
            }),
          )
          .timeout(const Duration(seconds: 15));

      if (res.statusCode == 401) {
        // Try to renew local session and retry once
        final renewed = await _handleUnauthorized();
        if (renewed) {
          final retryRes = await _pooled
              .post(
                Uri.parse('$_baseUrl/api/v1/files/rename'),
                headers: _authHeaders(),
                body: jsonEncode({
                  'old_path': oldPath,
                  'new_name': newName,
                }),
              )
              .timeout(const Duration(seconds: 15));

          if (retryRes.statusCode == 401) {
            return const FileOpResult(
              success: false,
              statusCode: 401,
              message: 'Your session has expired. Please log in again.',
            );
          }

          final ok = retryRes.statusCode == 200;
          return FileOpResult(
            success: ok,
            statusCode: retryRes.statusCode,
            message: ok
                ? 'Renamed successfully.'
                : _safeDetail(retryRes.body, fallback: 'Rename failed'),
          );
        }
        return const FileOpResult(
          success: false,
          statusCode: 401,
          message: 'Your session has expired. Please log in again.',
        );
      }

      final ok = res.statusCode == 200;

      return FileOpResult(
        success: ok,
        statusCode: res.statusCode,
        message: ok
            ? 'Renamed successfully.'
            : _safeDetail(res.body, fallback: 'Rename failed'),
      );
    } catch (e) {
      if (kDebugMode) {
        print('ApiService: Typed rename error -> $e');
      }

      return const FileOpResult(
        success: false,
        statusCode: null,
        message: 'Could not reach your laptop. Please try again.',
      );
    }
  }

  /// Typed delete. Same request as deleteFile(); adds status + reason.
  static Future<FileOpResult> deleteFileTyped({
    required String path,
  }) async {
    try {
      final res = await _pooled
          .delete(
            Uri.parse('$_baseUrl/api/v1/files/delete'),
            headers: _authHeaders(),
            body: jsonEncode({
              'target_path': path,
            }),
          )
          .timeout(const Duration(seconds: 15));

      if (res.statusCode == 401) {
        // Try to renew local session and retry once
        final renewed = await _handleUnauthorized();
        if (renewed) {
          final retryRes = await _pooled
              .delete(
                Uri.parse('$_baseUrl/api/v1/files/delete'),
                headers: _authHeaders(),
                body: jsonEncode({
                  'target_path': path,
                }),
              )
              .timeout(const Duration(seconds: 15));

          if (retryRes.statusCode == 401) {
            return const FileOpResult(
              success: false,
              statusCode: 401,
              message: 'Your session has expired. Please log in again.',
            );
          }

          final ok = retryRes.statusCode == 200;
          return FileOpResult(
            success: ok,
            statusCode: retryRes.statusCode,
            message: ok
                ? 'Deleted successfully.'
                : _safeDetail(retryRes.body, fallback: 'Delete failed'),
          );
        }
        return const FileOpResult(
          success: false,
          statusCode: 401,
          message: 'Your session has expired. Please log in again.',
        );
      }

      final ok = res.statusCode == 200;

      return FileOpResult(
        success: ok,
        statusCode: res.statusCode,
        message: ok
            ? 'Deleted successfully.'
            : _safeDetail(res.body, fallback: 'Delete failed'),
      );
    } catch (e) {
      if (kDebugMode) {
        print('ApiService: Typed delete error -> $e');
      }

      return const FileOpResult(
        success: false,
        statusCode: null,
        message: 'Could not reach your laptop. Please try again.',
      );
    }
  }

  /// Typed create-folder. Same request as createFolder(); adds reason.
  static Future<FileOpResult> createFolderTyped(
    String? parentPath,
    String folderName,
  ) async {
    try {
      final res = await _pooled
          .post(
            Uri.parse('$_baseUrl/api/v1/files/create-folder'),
            headers: _authHeaders(),
            body: jsonEncode({
              'parent_directory': parentPath ?? '',
              'folder_name': folderName,
            }),
          )
          .timeout(const Duration(seconds: 15));

      if (res.statusCode == 401) {
        // Try to renew local session and retry once
        final renewed = await _handleUnauthorized();
        if (renewed) {
          final retryRes = await _pooled
              .post(
                Uri.parse('$_baseUrl/api/v1/files/create-folder'),
                headers: _authHeaders(),
                body: jsonEncode({
                  'parent_directory': parentPath ?? '',
                  'folder_name': folderName,
                }),
              )
              .timeout(const Duration(seconds: 15));

          if (retryRes.statusCode == 401) {
            return const FileOpResult(
              success: false,
              statusCode: 401,
              message: 'Your session has expired. Please log in again.',
            );
          }

          final ok = retryRes.statusCode == 200;
          return FileOpResult(
            success: ok,
            statusCode: retryRes.statusCode,
            message: ok
                ? 'Folder created successfully.'
                : _safeDetail(retryRes.body,
                    fallback: 'Could not create folder'),
          );
        }
        return const FileOpResult(
          success: false,
          statusCode: 401,
          message: 'Your session has expired. Please log in again.',
        );
      }

      final ok = res.statusCode == 200;

      return FileOpResult(
        success: ok,
        statusCode: res.statusCode,
        message: ok
            ? 'Folder created successfully.'
            : _safeDetail(res.body, fallback: 'Could not create folder'),
      );
    } catch (e) {
      if (kDebugMode) {
        print('ApiService: Typed create-folder error -> $e');
      }

      return const FileOpResult(
        success: false,
        statusCode: null,
        message: 'Could not reach your laptop. Please try again.',
      );
    }
  }
  // ------------------------------------------------------------
  // TEMPORARY ONLINE TOKEN REFRESH FAILURE TEST
  // ------------------------------------------------------------

  // ------------------------------------------------------------
  // CLOUD SAVES (F10 Phase 1b)
  //
  // The laptop sends a file straight to the user's OneDrive. The phone
  // only starts the job, follows it and can cancel it.
  //
  // Transport order: pinned LAN (saved https address + paired
  // certificate pin + laptop capability), then the J-Cloud relay, then
  // the Cloudflare Quick Tunnel. The laptop classifies a relay request
  // as remote and the phone's relay proxy is http://127.0.0.1, so that
  // loopback base is accepted only from _relayRemoteAddress(), never as
  // a generic http base. Plain LAN HTTP is never offered; the laptop
  // refuses it with 403 export_needs_tunnel. The request carries the
  // upload address, which is a credential for that file. The address is
  // never logged here.
  //
  // The chosen base is frozen per job_id once startExport returns one.
  // Follow and cancel calls try the other candidate only to re-attach
  // to the SAME job; they never start a second job.
  // ------------------------------------------------------------

  static const String _exportUnreachableMessage =
      "Can't reach your laptop to save to the cloud. Make sure the laptop "
      'app is on and that this phone is connected to it, then try again.';

  /// Frozen export base per job id (memory only; bounded).
  static final Map<String, String> _exportJobBases = <String, String>{};

  static void _rememberExportBase(String jobId, String base) {
    if (!_exportJobBases.containsKey(jobId) && _exportJobBases.length >= 50) {
      _exportJobBases.remove(_exportJobBases.keys.first);
    }
    _exportJobBases[jobId] = base;
  }

  /// The saved LAN HTTPS address, only when it can be trusted for an
  /// export: https:// and a paired laptop certificate pin.
  static String? _exportLanCandidate() {
    final lan = _localAddress;
    if (lan == null || !lan.startsWith('https://') || !LaptopTrust.hasPin) {
      return null;
    }
    return lan;
  }

  /// Resolve the export transport: pinned LAN first, then relay, then
  /// Quick Tunnel.
  static Future<_ExportResolution> _resolveExport() async {
    var sawCandidate = false;
    var needsUpdate = false;

    final lan = _exportLanCandidate();
    if (lan != null) {
      sawCandidate = true;
      final probe = await _exportHealth(lan);
      if (probe.support == ExportSupport.supported && probe.lanExport) {
        return _ExportResolution(lan, ExportSupport.supported);
      }
      if (probe.support == ExportSupport.laptopNeedsUpdate) {
        needsUpdate = true;
      }
    }

    final relay = await _relayRemoteAddress();
    if (relay != null && relay.isNotEmpty) {
      sawCandidate = true;
      final probe = await _exportHealth(relay);
      if (probe.support == ExportSupport.supported) {
        return _ExportResolution(relay, probe.support);
      }
      if (probe.support == ExportSupport.laptopNeedsUpdate) needsUpdate = true;
    }

    var tunnel = await _fetchTunnelAddress();
    if (tunnel != null && tunnel.startsWith('https://')) {
      sawCandidate = true;
      _remoteAddress = tunnel;
      var probe = await _exportHealth(tunnel);
      if (probe.support == ExportSupport.unreachable) {
        // A stale tunnel address (the tunnel changes when the laptop
        // restarts) is refreshed once.
        final fresh = await _fetchTunnelAddress();
        if (fresh != null && fresh.startsWith('https://') && fresh != tunnel) {
          tunnel = fresh;
          _remoteAddress = fresh;
          probe = await _exportHealth(fresh);
        }
      }
      if (probe.support == ExportSupport.supported) {
        return _ExportResolution(tunnel, probe.support);
      }
      if (probe.support == ExportSupport.laptopNeedsUpdate) {
        needsUpdate = true;
      }
    }

    if (needsUpdate) {
      return const _ExportResolution(null, ExportSupport.laptopNeedsUpdate);
    }
    if (sawCandidate) {
      return const _ExportResolution(null, ExportSupport.unreachable);
    }
    return const _ExportResolution(null, ExportSupport.noRemoteAccess);
  }

  static Future<String?> _exportBaseUrl() async {
    final resolved = await _resolveExport();
    return resolved.base;
  }

  /// Candidate export bases other than [failedBase], used only to
  /// re-attach to an existing job (GET and cancel).
  static Future<List<String>> _otherExportCandidates(
    String failedBase,
  ) async {
    final out = <String>[];
    final lan = _exportLanCandidate();
    if (lan != null && lan != failedBase) {
      out.add(lan);
    }
    final relay = await _relayRemoteAddress();
    if (relay != null && relay.isNotEmpty && relay != failedBase) {
      out.add(relay);
    }
    final tunnel = await _fetchTunnelAddress();
    if (tunnel != null &&
        tunnel.startsWith('https://') &&
        tunnel != failedBase) {
      _remoteAddress = tunnel;
      out.add(tunnel);
    }
    return out;
  }

  static Future<_ExportProbe> _exportHealth(String base) async {
    try {
      final res = await _pooled
          .get(Uri.parse('$base/api/v1/health'))
          .timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) {
        return const _ExportProbe(ExportSupport.unreachable);
      }
      final data = jsonDecode(res.body);
      if (data is! Map || data['service'] != 'j-cloud-laptop') {
        return const _ExportProbe(ExportSupport.unreachable);
      }
      final transports = data['export_transports'];
      final lanExport = transports is List && transports.contains('lan');
      final features = data['features'];
      if (features is List && features.contains('exports')) {
        return _ExportProbe(ExportSupport.supported, lanExport: lanExport);
      }
      return _ExportProbe(
        ExportSupport.laptopNeedsUpdate,
        lanExport: lanExport,
      );
    } catch (e) {
      AppLog.w('ApiService', 'Cloud-save check failed (${e.runtimeType})');
      return const _ExportProbe(ExportSupport.unreachable);
    }
  }

  /// Can the laptop do a cloud save right now? Probes pinned LAN first,
  /// then relay, then the Quick Tunnel (a stale tunnel address is
  /// refreshed once).
  static Future<ExportSupport> checkExportSupport() async {
    final resolved = await _resolveExport();
    return resolved.support;
  }

  static String _exportMessage(String? code, http.Response res) {
    switch (code) {
      case 'export_premium_required':
        return 'Saving to the cloud is part of the Premium plan.';
      case 'export_needs_tunnel':
        return _exportUnreachableMessage;
      case 'export_queue_full':
        return 'The laptop is already handling several cloud saves. Try '
            'again when one finishes.';
      case 'export_file_missing':
        return 'That file is no longer on the laptop.';
      case 'export_file_changed':
        return 'The file changed on the laptop. Refresh and try again.';
      case 'export_bad_destination':
        return 'The laptop did not accept that cloud destination.';
    }
    if (res.statusCode == 401) {
      return 'Your laptop session has ended. Sign in again.';
    }
    return _safeDetail(
      res.body,
      fallback: 'The laptop could not start the cloud save.',
    );
  }

  /// Ask the laptop to send [path] to the cloud upload address.
  static Future<ExportStart> startExport({
    required String path,
    required String provider,
    required String sessionUrl,
    required int totalBytes,
    String? fileName,
  }) async {
    final base = await _exportBaseUrl();
    if (base == null) {
      return const ExportStart.failed(_exportUnreachableMessage);
    }

    final payload = jsonEncode(<String, dynamic>{
      'path': path,
      'provider': provider,
      'session_url': sessionUrl,
      'total_bytes': totalBytes,
      if (fileName != null) 'file_name': fileName,
    });

    Future<http.Response?> post(String target) async {
      try {
        return await _pooled
            .post(
              Uri.parse('$target/api/v1/exports'),
              headers: _authHeaders(),
              body: payload,
            )
            .timeout(const Duration(seconds: 30));
      } catch (e) {
        AppLog.w('ApiService', 'Cloud save request failed (${e.runtimeType})');
        return null;
      }
    }

    Future<ExportStart> attempt(String target) async {
      var res = await post(target);
      if (res == null) {
        return const ExportStart.failed(_exportUnreachableMessage);
      }

      if (res.statusCode == 401) {
        final renewed = await _handleUnauthorized();
        if (!renewed) {
          return const ExportStart.failed(
            'Your laptop session has ended. Sign in again.',
          );
        }
        res = await post(target);
        if (res == null) {
          return const ExportStart.failed(_exportUnreachableMessage);
        }
      }

      if (res.statusCode >= 200 && res.statusCode < 300) {
        final data = jsonDecode(res.body);
        final id = data is Map ? data['job_id'] : null;
        if (id != null) {
          final jobId = id.toString();
          _rememberExportBase(jobId, target);
          return ExportStart.started(jobId);
        }
        return const ExportStart.failed(
          'The laptop did not confirm the save. Try again.',
        );
      }

      final code = _errorCode(res);
      AppLog.w('ApiService', 'Cloud save refused -> ${res.statusCode} $code');
      return ExportStart.failed(
        _exportMessage(code, res),
        code: code,
        statusCode: res.statusCode,
      );
    }

    final first = await attempt(base);
    if (first.jobId != null || first.code != 'export_needs_tunnel') {
      return first;
    }

    // The laptop refused this transport as unable to carry exports
    // (403 export_needs_tunnel, so no job was created). Try the other
    // candidate once. A transport error above is never retried: the job
    // may already exist on the laptop.
    var last = first;
    for (final other in await _otherExportCandidates(base)) {
      final retry = await attempt(other);
      last = retry;
      if (retry.jobId != null || retry.code != 'export_needs_tunnel') {
        return retry;
      }
    }
    return last;
  }

  /// Current state of a cloud save, or null when the laptop could not
  /// be reached this time.
  ///
  /// Uses the base frozen for [jobId] after startExport. When that base
  /// stops answering, the other candidate is tried for the same job_id
  /// only (GET, re-attach only; never a new job).
  static Future<ExportJobStatus?> fetchExport(String jobId) async {
    final base = _exportJobBases[jobId] ?? await _exportBaseUrl();
    if (base == null) return null;

    final status = await _fetchExportAt(base, jobId);
    if (status != null) return _noteExportContact(jobId, base, status);

    for (final other in await _otherExportCandidates(base)) {
      final viaOther = await _fetchExportAt(other, jobId);
      if (viaOther != null) return _noteExportContact(jobId, other, viaOther);
    }
    return null;
  }

  static ExportJobStatus _noteExportContact(
    String jobId,
    String base,
    ExportJobStatus status,
  ) {
    switch (status.status) {
      case 'done':
      case 'failed':
      case 'cancelled':
      case 'missing':
        _exportJobBases.remove(jobId);
        break;
      default:
        _rememberExportBase(jobId, base);
    }
    return status;
  }

  static Future<ExportJobStatus?> _fetchExportAt(
    String base,
    String jobId,
  ) async {
    Future<http.Response?> get() async {
      try {
        return await _pooled
            .get(
              Uri.parse('$base/api/v1/exports/${Uri.encodeComponent(jobId)}'),
              headers: _authHeaders(),
            )
            .timeout(const Duration(seconds: 15));
      } catch (e) {
        AppLog.w('ApiService', 'Cloud save poll failed (${e.runtimeType})');
        return null;
      }
    }

    var res = await get();
    if (res == null) return null;

    if (res.statusCode == 401) {
      final renewed = await _handleUnauthorized();
      if (!renewed) return const ExportJobStatus.signedOut();
      res = await get();
      if (res == null) return null;
    }

    if (res.statusCode == 404) return const ExportJobStatus.missing();
    if (res.statusCode == 401) return const ExportJobStatus.signedOut();
    if (res.statusCode != 200) return null;

    final data = jsonDecode(res.body);
    if (data is! Map) return null;
    return ExportJobStatus.fromJson(data.cast<String, dynamic>());
  }

  /// F10 Phase 3. The laptop's most recent cloud saves for this account
  /// (newest first, at most 50), or null when it could not be reached.
  static Future<List<ExportJobStatus>?> listExports() async {
    final base = await _exportBaseUrl();
    if (base == null) return null;

    var res = await _pooled
        .get(
          Uri.parse('$base/api/v1/exports'),
          headers: _authHeaders(),
        )
        .timeout(const Duration(seconds: 15));

    if (res.statusCode == 401) {
      final renewed = await _handleUnauthorized();
      if (renewed) {
        res = await _pooled
            .get(
              Uri.parse('$base/api/v1/exports'),
              headers: _authHeaders(),
            )
            .timeout(const Duration(seconds: 15));
      } else {
        return null;
      }
    }

    if (res.statusCode != 200) return null;

    final data = jsonDecode(res.body);
    if (data is! Map) return null;
    final list = data['exports'];
    if (list is! List) return null;

    final out = <ExportJobStatus>[];
    for (final item in list) {
      if (item is Map) {
        out.add(ExportJobStatus.fromJson(item.cast<String, dynamic>()));
      }
    }
    return out;
  }

  /// Ask the laptop to stop a cloud save. True when it accepted.
  ///
  /// Uses the base frozen for [jobId]; if that base stops answering, the
  /// other candidate is tried for the same job_id only.
  static Future<bool> cancelExport(String jobId) async {
    final base = _exportJobBases[jobId] ?? await _exportBaseUrl();
    if (base == null) return false;

    var answered = await _cancelExportAt(base, jobId);
    if (answered != null) return answered;

    for (final other in await _otherExportCandidates(base)) {
      answered = await _cancelExportAt(other, jobId);
      if (answered != null) return answered;
    }
    return false;
  }

  /// Null means the transport did not give a usable answer.
  static Future<bool?> _cancelExportAt(String base, String jobId) async {
    Future<http.Response?> post() async {
      try {
        return await _pooled
            .post(
              Uri.parse(
                '$base/api/v1/exports/${Uri.encodeComponent(jobId)}/cancel',
              ),
              headers: _authHeaders(),
            )
            .timeout(const Duration(seconds: 15));
      } catch (e) {
        AppLog.w('ApiService', 'Cloud save cancel failed (${e.runtimeType})');
        return null;
      }
    }

    var res = await post();
    if (res == null) return null;

    if (res.statusCode == 401) {
      final renewed = await _handleUnauthorized();
      if (!renewed) return false;
      res = await post();
      if (res == null) return null;
    }

    if (res.statusCode >= 500) return null;
    return res.statusCode >= 200 && res.statusCode < 300;
  }

  // ============================================================
  // RESTORED MEMBERS
  // ------------------------------------------------------------
  // This file lost the file-browsing, preview, plan, power,
  // wake, restart and notification-connection members below.
  // They are still used by screens, widgets and services, so
  // they are restored verbatim from the last committed version
  // (HEAD) of this file. The renewal implementation is unchanged.
  // ============================================================

  /// Typed plan status (D06 remainder). Runs fetchSubscriptionStatus()
  /// unchanged, so the saved plan and the online-check state update
  /// exactly as before, and adds why it failed.
  static Future<ApiResult<Map<String, dynamic>>>
      fetchSubscriptionStatusResult() async {
    final data = await fetchSubscriptionStatus();

    if (data != null) {
      return ApiResult<Map<String, dynamic>>.success(data);
    }

    if (lastOnlineCheck == 'unreachable') {
      return ApiResult<Map<String, dynamic>>.error(
        FailureKind.unreachable,
        'Could not reach My Cloud online. Showing your saved plan.',
        scope: ApiScope.online,
      );
    }

    return ApiResult<Map<String, dynamic>>.error(
      FailureKind.unauthorized,
      'You are not signed in. Please sign in again.',
      scope: ApiScope.online,
    );
  }

  /// Item 3A: read-only observation; never changes credentials or opens pairing.
  /// A private client is closed on timeout so probes do not accumulate sockets.
  static Future<ApiResult<Map<String, dynamic>>>
      fetchNotificationConnectionResult() async {
    final client = http.Client();
    try {
      final res = await client
          .get(
            Uri.parse('$_baseUrl/api/v1/system/info'),
            headers: _authHeaders(),
          )
          .timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body);
        if (decoded is Map<String, dynamic>) {
          return ApiResult<Map<String, dynamic>>.success(decoded);
        }
        return ApiResult<Map<String, dynamic>>.error(
          FailureKind.malformedResponse,
          defaultMessageFor(FailureKind.malformedResponse),
          scope: ApiScope.laptop,
        );
      }
      return ApiResult<Map<String, dynamic>>.failure(_failureFromResponse(res));
    } catch (e) {
      return ApiResult<Map<String, dynamic>>.failure(_failureFromException(e));
    } finally {
      client.close();
    }
  }

  static Map<String, String> get previewHeaders => _mediaHeaders();

  /// Directory listing, with the reason attached on failure (D06).
  ///
  /// The old bool/empty-list shape could not tell the UI whether a
  /// directory was empty, outside the allowed folders, gated behind a
  /// plan, or simply unreachable. All four produced `[]`, which is why
  /// the browser said "This folder is empty" for every one of them.
  static Future<ApiResult<List<AppFile>>> fetchFilesResult({
    String? directoryPath,
  }) async {
    try {
      final uri = Uri.parse(
        '$_baseUrl/api/v1/files/browse',
      ).replace(
        queryParameters: (directoryPath != null && directoryPath.isNotEmpty)
            ? {
                'directory_path': directoryPath,
              }
            : null,
      );

      final res = await _pooled
          .get(
            uri,
            headers: _authHeaders(),
          )
          .timeout(dataRequestTimeout);

      if (kDebugMode) {
        print('FILES: $uri -> ${res.statusCode}');
      }

      if (res.statusCode == 401) {
        await _handleUnauthorized();

        return ApiResult<List<AppFile>>.failure(
          _failureFromResponse(res),
        );
      }

      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body);

        final List list = decoded is Map ? (decoded['items'] ?? []) : decoded;

        return ApiResult<List<AppFile>>.success(
          list.map((item) => AppFile.fromJson(item)).toList(),
        );
      }

      return ApiResult<List<AppFile>>.failure(
        _failureFromResponse(res),
      );
    } catch (e) {
      if (kDebugMode) {
        print('FETCH FILES ERROR: $e');
      }

      return ApiResult<List<AppFile>>.failure(
        _failureFromException(e),
      );
    }
  }

  /// Legacy shape. Kept so existing call sites compile unchanged.
  /// Prefer [fetchFilesResult] in anything new or anything being edited.
  static Future<List<AppFile>> fetchFiles({
    String? directoryPath,
  }) async {
    final result = await fetchFilesResult(
      directoryPath: directoryPath,
    );

    return result.orElse(<AppFile>[]);
  }

  static Future<ApiResult<PagedFiles>> fetchFilesPagedResult({
    String? directoryPath,
    int? limit,
    int offset = 0,
  }) async {
    try {
      final params = <String, String>{};

      if (directoryPath != null && directoryPath.isNotEmpty) {
        params['directory_path'] = directoryPath;
      }

      if (limit != null) {
        params['limit'] = limit.toString();
      }

      if (offset > 0) {
        params['offset'] = offset.toString();
      }

      final uri = Uri.parse(
        '$_baseUrl/api/v1/files/browse',
      ).replace(
        queryParameters: params.isEmpty ? null : params,
      );

      final res = await _pooled
          .get(
            uri,
            headers: _authHeaders(),
          )
          .timeout(dataRequestTimeout);

      if (res.statusCode == 401) {
        await _handleUnauthorized();

        return ApiResult<PagedFiles>.failure(
          _failureFromResponse(res),
        );
      }

      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body);

        final Map map = decoded is Map ? decoded : <String, dynamic>{};

        final List list = (map['items'] ?? []);

        final items = list.map((item) => AppFile.fromJson(item)).toList();

        // Only trust a total the server actually sent. Falling back to
        // items.length used to make every response look like a complete
        // final page, which is honest by accident today and would be a
        // silent bug the moment the server starts slicing.
        final serverTotal = map['total'];
        final paginated = serverTotal is int;

        return ApiResult<PagedFiles>.success(
          PagedFiles(
            items: items,
            total: paginated ? serverTotal : items.length,
            offset: offset,
            limit: limit,
            serverPaginated: paginated,
          ),
        );
      }

      return ApiResult<PagedFiles>.failure(
        _failureFromResponse(res),
      );
    } catch (e) {
      if (kDebugMode) {
        print('FETCH FILES PAGED ERROR: $e');
      }

      return ApiResult<PagedFiles>.failure(
        _failureFromException(e),
      );
    }
  }

  /// Legacy shape. Prefer [fetchFilesPagedResult].
  static Future<PagedFiles> fetchFilesPaged({
    String? directoryPath,
    int? limit,
    int offset = 0,
  }) async {
    final result = await fetchFilesPagedResult(
      directoryPath: directoryPath,
      limit: limit,
      offset: offset,
    );

    return result.orElse(PagedFiles.empty);
  }

  /// Headers for a MEDIA request (image/video stream).
  ///
  /// Deliberately does NOT set Content-Type: the request has no
  /// body, and advertising application/json on a media GET is
  /// wrong. Only the bearer token is sent.
  static Map<String, String> _mediaHeaders() {
    final headers = <String, String>{};

    if (_localToken != null && _localToken!.isNotEmpty) {
      headers['Authorization'] = 'Bearer $_localToken';
    }

    return headers;
  }

  /// The authenticated URL for the preview endpoint.
  ///
  /// Used by Image.network and VideoPlayerController, which take a
  /// URL plus a headers map rather than a Dart-side fetch.
  static String previewUrl(String filePath) {
    return Uri.parse('$_baseUrl/api/v1/files/preview')
        .replace(queryParameters: {'file_path': filePath}).toString();
  }

  /// S9: the address video_player should open. On Wi-Fi the laptop's
  /// certificate is checked by this app, which the phone's media
  /// player cannot do, so the video goes through LanVideoRelay
  /// (127.0.0.1 only). Over the tunnel the normal address is used.
  /// Pass the result to releaseVideoUrl() when the player closes.
  static Future<String> videoUrl(String filePath) async {
    final direct = previewUrl(filePath);

    final uri = Uri.parse(direct);

    if (uri.scheme == 'https' && uri.port == LaptopTrust.lanPort) {
      return (await LanVideoRelay.open(uri)).toString();
    }

    return direct;
  }

  static void releaseVideoUrl(String url) {
    LanVideoRelay.close(url);
  }

  /// Ask the laptop whether a preview is available, WITHOUT
  /// transferring the file.
  ///
  /// Returns an enum rather than a status code so the viewer screen
  /// never has to parse HTTP itself.
  ///
  /// 200 -> allowed
  /// 402 -> plan limit  (the backend's explicit "your plan does not
  ///                     cover this" signal; video on Basic)
  /// anything else -> failed
  static Future<PreviewAccess> checkPreviewAccess(
    String filePath,
  ) async {
    try {
      final uri = Uri.parse('$_baseUrl/api/v1/files/preview')
          .replace(queryParameters: {'file_path': filePath});

      // HEAD: the laptop answers without sending the file, so
      // checking a large video costs nothing (F1).
      final res = await _pooled
          .head(uri, headers: _mediaHeaders())
          .timeout(const Duration(seconds: 15));

      if (res.statusCode == 200 || res.statusCode == 206) {
        return PreviewAccess.allowed;
      }
      if (res.statusCode == 402) return PreviewAccess.planLimit;
      if (res.statusCode == 415) return PreviewAccess.unsupported;

      AppLog.w('ApiService', 'Preview check refused: ${res.statusCode}');
      return PreviewAccess.failed;
    } catch (e) {
      AppLog.w('ApiService', 'Preview check error: $e');
      return PreviewAccess.failed;
    }
  }

  /// Largest text preview read from the laptop (512 KB).
  static const int previewTextLimit = 512 * 1024;

  /// Reads the start of a text file for the viewer, capped at
  /// [previewTextLimit] with a byte range. Uses the preview
  /// address, so it does not count as a download.
  static Future<ApiResult<PreviewText>> fetchPreviewText(
    String filePath,
  ) async {
    try {
      final headers = _mediaHeaders();
      headers['Range'] = 'bytes=0-${previewTextLimit - 1}';

      final res = await _pooled
          .get(Uri.parse(previewUrl(filePath)), headers: headers)
          .timeout(const Duration(seconds: 20));

      if (res.statusCode == 200 || res.statusCode == 206) {
        var truncated = false;

        final range = res.headers['content-range'];
        if (range != null) {
          final slash = range.lastIndexOf('/');
          final total =
              slash == -1 ? null : int.tryParse(range.substring(slash + 1));
          truncated = total != null && total > res.bodyBytes.length;
        }

        return ApiResult<PreviewText>.success(
          PreviewText(
            text: utf8.decode(res.bodyBytes, allowMalformed: true),
            truncated: truncated,
          ),
        );
      }

      AppLog.w('ApiService', 'Text preview refused: ${res.statusCode}');
      return ApiResult<PreviewText>.failure(_failureFromResponse(res));
    } catch (e) {
      return ApiResult<PreviewText>.failure(_failureFromException(e));
    }
  }

  /// Largest PDF the viewer will fetch for a preview (50 MB).
  /// Bigger files get "Download instead".
  static const int previewPdfLimit = 50 * 1024 * 1024;

  /// Fetches a file from the preview address into [savePath] so the
  /// PDF viewer can open it. Uses the preview address, so it does not
  /// count as a download. Refuses files over [maxBytes] and never
  /// leaves a partial file behind.
  static Future<ApiResult<int>> fetchPreviewFile(
    String filePath,
    String savePath, {
    int maxBytes = previewPdfLimit,
  }) async {
    final client = http.Client();
    final target = File(savePath);

    ApiResult<int> tooLarge() {
      return ApiResult<int>.failure(
        ApiFailure(
          kind: FailureKind.unknown,
          message: 'This file is too large to preview. '
              'You can download it instead.',
          scope: ApiScope.laptop,
          code: 'preview_too_large',
        ),
      );
    }

    Future<void> removePartial() async {
      try {
        if (await target.exists()) await target.delete();
      } catch (_) {}
    }

    try {
      final request = http.Request('GET', Uri.parse(previewUrl(filePath)));
      request.headers.addAll(_mediaHeaders());

      final streamed =
          await client.send(request).timeout(const Duration(seconds: 20));

      if (streamed.statusCode != 200) {
        final res = await http.Response.fromStream(streamed);
        AppLog.w('ApiService', 'File preview refused: ${res.statusCode}');
        return ApiResult<int>.failure(_failureFromResponse(res));
      }

      final declared = streamed.contentLength;
      if (declared != null && declared > maxBytes) {
        return tooLarge();
      }

      final sink = target.openWrite();
      var received = 0;
      var overLimit = false;

      try {
        // A stalled connection fails after 30 s without data rather
        // than leaving the viewer spinning forever.
        await for (final chunk
            in streamed.stream.timeout(const Duration(seconds: 30))) {
          received += chunk.length;
          if (received > maxBytes) {
            overLimit = true;
            break;
          }
          sink.add(chunk);
        }
      } finally {
        await sink.close();
      }

      if (overLimit) {
        await removePartial();
        return tooLarge();
      }

      return ApiResult<int>.success(received);
    } catch (e) {
      await removePartial();
      AppLog.w('ApiService', 'File preview error: $e');
      return ApiResult<int>.failure(_failureFromException(e));
    } finally {
      client.close();
    }
  }

  /// True when a response represents a PLAN limit rather than a
  /// failure.
  ///
  /// 402 is the preview endpoint's explicit signal. 403 with a
  /// known plan-limit phrase covers the routes that already use
  /// 403 (folder creation, remote access), so the upgrade dialog
  /// works today without migrating every route at once.
  ///
  /// The string matching is deliberately narrow: it must not
  /// mistake a sandbox refusal ("outside allowed folders") or an
  /// auth failure for a paywall, or the user would be offered an
  /// upgrade for a problem buying Premium cannot fix.
  static bool isPlanLimitResponse(int status, String body) {
    if (status == 402) return true;

    if (status != 403) return false;

    final lower = body.toLowerCase();

    return lower.contains('premium subscription is required') ||
        lower.contains('requires premium') ||
        lower.contains('an active subscription is required') ||
        // F4: the laptop's "no active plan" refusal on file routes.
        lower.contains('an active basic or premium subscription');
  }

  /// F4: distinguish daily allowance refusals from other HTTP 429s.
  static bool isDailyTransferLimitResponse(int? status, String message) {
    if (status != 429) return false;
    final lower = message.toLowerCase();
    return lower.contains('daily') &&
        lower.contains('limit') &&
        (lower.contains('upload') ||
            lower.contains('download') ||
            lower.contains('usage'));
  }

  /// A transfer should offer plans only when the refusal identifies
  /// an allowance or subscription problem, never for a bare 403/429.
  static bool isTransferUpgradeResponse(
    int? status,
    String message, {
    String? code,
  }) {
    if (isDailyTransferLimitResponse(status, message)) return true;
    if (status == 403 && code == 'export_premium_required') return true;
    return status != null && isPlanLimitResponse(status, message);
  }

  static Future<ApiResult<List<AppFile>>> fetchRecentFilesResult({
    int limit = 5,
  }) async {
    try {
      final uri = Uri.parse(
        '$_baseUrl/api/v1/files/recent',
      ).replace(
        queryParameters: {
          'limit': limit.toString(),
        },
      );

      final res = await _pooled
          .get(
            uri,
            headers: _authHeaders(),
          )
          .timeout(dataRequestTimeout);

      if (kDebugMode) {
        print('RECENTS: $uri -> ${res.statusCode}');
      }

      if (res.statusCode == 401) {
        await _handleUnauthorized();

        return ApiResult<List<AppFile>>.failure(
          _failureFromResponse(res),
        );
      }

      if (res.statusCode == 404) {
        final files = (await fetchFilesResult()).orElse(<AppFile>[]);

        final onlyFiles = files.where((f) => !f.isFolder).toList()
          ..sort(
            (a, b) => b.modified.compareTo(a.modified),
          );

        return ApiResult<List<AppFile>>.success(
          onlyFiles.take(limit).toList(),
        );
      }

      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body);

        final List list = decoded is Map ? (decoded['items'] ?? []) : decoded;

        return ApiResult<List<AppFile>>.success(
          list
              .map((item) => AppFile.fromJson(item as Map<String, dynamic>))
              .toList(),
        );
      }

      return ApiResult<List<AppFile>>.failure(
        _failureFromResponse(res),
      );
    } catch (e) {
      if (kDebugMode) {
        print('RECENTS ERROR: $e');
      }

      return ApiResult<List<AppFile>>.failure(
        _failureFromException(e),
      );
    }
  }

  /// Legacy list shape for the Home card. Empty on any failure.
  static Future<List<AppFile>> fetchRecentFiles({
    int limit = 5,
  }) async {
    final result = await fetchRecentFilesResult(limit: limit);

    return result.orElse(<AppFile>[]);
  }

  static Future<File?> downloadFile({
    required String filePath,
    required String savePath,
  }) async {
    try {
      final uri = Uri.parse(
        '$_baseUrl/api/v1/files/download',
      ).replace(
        queryParameters: {
          'file_path': filePath,
        },
      );

      final res = await _pooled
          .get(
            uri,
            headers: _authHeaders(),
          )
          .timeout(const Duration(seconds: 15));

      if (res.statusCode == 401) {
        await _handleUnauthorized();
        return null;
      }

      if (res.statusCode == 200) {
        final file = File(savePath);

        await file.writeAsBytes(
          res.bodyBytes,
        );

        return file;
      }

      if (kDebugMode) {
        print(
          'ApiService: Download failed -> '
          '${res.statusCode}: ${res.body}',
        );
      }
    } catch (e) {
      if (kDebugMode) {
        print(
          'ApiService: Download error -> $e',
        );
      }
    }

    return null;
  }

  /// How long a streamed download may go without a chunk before the
  /// attempt is abandoned and resumed. A relay leg that goes half-open
  /// never closes the stream, so without this the transfer waits
  /// forever. Production uses 45 s; tests shorten it.
  @visibleForTesting
  static Duration downloadStallTimeout = const Duration(seconds: 45);

  /// Re-establish the transport for a resume attempt.
  ///
  /// A relay drop closes the local proxy, so the retry must use the
  /// CURRENT base URL. In remote mode ask the relay directly: it reuses
  /// a live session and creates a new one otherwise, without the LAN
  /// sweep a full resolve performs. Anything else falls back to the
  /// ordinary resolver.
  static Future<void> _reestablishRelayBaseUrl() async {
    try {
      if (_connectionMode == 'remote') {
        final relayUrl = await RelayService.ensureRelayBaseUrl();
        if (relayUrl != null && relayUrl.isNotEmpty) {
          _baseUrl = relayUrl;
          return;
        }
      }
      await resolveActiveUrl();
    } catch (_) {
      // Keep the current base URL; the caller's attempt cap bounds us.
    }
  }

  static Future<File?> downloadFileStreamed({
    required String filePath,
    required String savePath,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,

    /// Called once, before the first chunk, with the value of the
    /// Content-Length header. Receives -1 when the server does not send
    /// one (chunked responses). D52: without this the caller had no way
    /// to learn the size until the download finished, so every byte
    /// counter read 0 for the whole transfer and then jumped to full.
    void Function(int totalBytes)? onTotalBytes,

    /// F4: report the laptop's refusal without changing the File? API.
    void Function(ApiFailure failure)? onFailure,
  }) async {
    // Resumable download — phone half of B2
    // (RELAY_DOWNLOAD_STABILITY_FIX_DESIGN.md §4.3). Track the received
    // offset and the resume token across attempts. After a mid-body drop
    // the local proxy may be gone, so re-establish the base URL first,
    // then retry with `Range: bytes=<received>-` plus
    // `X-JCloud-Download-Token` and append to the sink. A 200 on a
    // continuation means the Range was ignored or the file changed:
    // truncate and restart from zero. A 403 download_session_invalid
    // means the token is no good (e.g. the laptop restarted): restart
    // from zero without it, which pays one new allowance. Attempts are
    // capped with backoff.
    // A relay drop costs one attempt but not the transfer: an attempt
    // that moved the offset is free, and only consecutive attempts that
    // made no progress exhaust the budget. A 50 MB file needs several
    // sessions at ~6-10 MB each, so a flat cap of 5 could never finish
    // it (RELAY_TRANSFER_STABILITY_FINDINGS.md).
    const maxAttempts = 60;
    const maxNoProgressAttempts = 5;
    const tokenHeader = 'x-jcloud-download-token';
    const invalidSessionCode = 'download_session_invalid';

    final client = http.Client();

    // P0-2: while this transfer runs the health probe gets a wider budget
    // and a probe timeout stops being evidence that the laptop is gone.
    beginLaptopTransfer();

    try {
      final file = File(savePath);
      var received = 0;
      var total = -1;
      String? resumeToken;
      var zeroRestarts = 0;
      var attempts = 0;
      var noProgress = 0;
      var lastReceived = 0;

      bool exhausted() =>
          attempts >= maxAttempts || noProgress >= maxNoProgressAttempts;

      void recordFailure() {
        if (received > lastReceived) {
          lastReceived = received;
          noProgress = 0;
        } else {
          noProgress++;
        }
      }

      while (true) {
        if (exhausted()) break;
        attempts++;

        // Already holding the whole file: nothing left to request.
        if (total > 0 && received >= total) {
          onProgress?.call(1.0);
          return file;
        }

        final canResume =
            received > 0 && resumeToken != null && resumeToken.isNotEmpty;
        if (!canResume) {
          received = 0;
        }

        if (canResume) {
          // The proxy that served the previous attempt may be closed
          // (relay session drop); re-establish the transport so the
          // retry uses the CURRENT base URL — the proxy port can change.
          await _reestablishRelayBaseUrl();
        }

        final uri = Uri.parse(
          '$_baseUrl/api/v1/files/download',
        ).replace(
          queryParameters: {
            'file_path': filePath,
          },
        );

        final request = http.Request('GET', uri);
        request.headers.addAll(_authHeaders());
        if (canResume) {
          request.headers['Range'] = 'bytes=$received-';
          request.headers[tokenHeader] = resumeToken;
        }

        final http.StreamedResponse response;
        try {
          response =
              await client.send(request).timeout(const Duration(seconds: 30));
        } catch (e) {
          // Could not even reach the laptop. Only a continuation is
          // worth retrying; a fresh transfer fails as before.
          if (canResume) {
            recordFailure();
            if (!exhausted()) {
              if (kDebugMode) {
                print('ApiService: streamed download send failed at byte '
                    '$received -> $e');
              }
              await Future.delayed(Duration(milliseconds: 300 * attempts));
              continue;
            }
          }
          rethrow;
        }

        if (response.statusCode == 401) {
          await _handleUnauthorized();
          final refusal = await http.Response.fromStream(response);
          onFailure?.call(_failureFromResponse(refusal));
          return null;
        }

        if (response.statusCode == 200 || response.statusCode == 206) {
          // A 200 on a continuation means the Range was ignored or the
          // file changed: this body is a fresh transfer, truncate first.
          // A 206 must start exactly at `received` or it cannot be
          // appended.
          var append = false;
          if (response.statusCode == 206) {
            final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(
              response.headers['content-range'] ?? '',
            );
            if (match == null || int.parse(match.group(1)!) != received) {
              // Body does not line up with what we hold: drop the
              // partial file and let the loop restart without a Range.
              received = 0;
              resumeToken = null;
              await response.stream.drain();
              continue;
            }
            append = true;
            final rangeTotal = int.parse(match.group(3)!);
            if (rangeTotal > 0) {
              total = rangeTotal;
              onTotalBytes?.call(total);
            }
          } else {
            if (canResume) {
              received = 0;
            }
            total = response.contentLength ?? -1;
            if (onTotalBytes != null) {
              onTotalBytes(total);
            }
          }

          // The server rotates the token on every response.
          final newToken = response.headers[tokenHeader];
          if (newToken != null && newToken.isNotEmpty) {
            resumeToken = newToken;
          }

          final sink = file.openWrite(
            mode: append ? FileMode.append : FileMode.write,
          );

          try {
            // A relay leg that goes half-open never closes the stream:
            // without this deadline the download waits forever. The
            // timer resets on every chunk, so a slow-but-moving
            // transfer is unaffected.
            await for (final chunk in
                response.stream.timeout(downloadStallTimeout)) {
              if (isCancelled != null && isCancelled()) {
                await sink.close();
                try {
                  if (await file.exists()) {
                    await file.delete();
                  }
                } catch (_) {
                  // best-effort cleanup
                }
                return null;
              }

              sink.add(chunk);
              received += chunk.length;

              // P0-2: bytes from the laptop are proof of life.
              noteLaptopPayload();

              if (onProgress != null && total > 0) {
                onProgress(received / total);
              }
            }
          } catch (e) {
            // Mid-body drop (relay session close, lost connection, or
            // the stall watchdog): keep what was written and retry from
            // `received`.
            await sink.close();
            recordFailure();
            if (exhausted()) {
              onFailure?.call(_failureFromException(e));
              return null;
            }
            if (kDebugMode) {
              print('ApiService: streamed download interrupted at byte '
                  '$received -> $e');
            }
            await Future.delayed(Duration(milliseconds: 300 * attempts));
            continue;
          }
          await sink.close();

          if (total > 0 && received >= total) {
            onProgress?.call(1.0);
            return file;
          }
          if (total > 0 && received < total) {
            // Clean EOF but short: the token is still valid, fetch the
            // rest from `received`.
            recordFailure();
            if (!exhausted()) {
              continue;
            }
            onFailure?.call(ApiFailure(
              kind: FailureKind.unknown,
              message: defaultMessageFor(FailureKind.unknown),
              scope: ApiScope.laptop,
              cause: 'truncated body',
            ));
            return null;
          }

          // Total unknown (chunked): trust the clean EOF.
          onProgress?.call(1.0);
          return file;
        }

        // Read the error body only on a refusal, before opening a file.
        final refusal = await http.Response.fromStream(response);

        if (response.statusCode == 403 &&
            _errorCode(refusal) == invalidSessionCode) {
          // Token missing/forged/expired/spent (e.g. the laptop
          // restarted): restart from zero, once, without the token.
          // That pays one new allowance.
          if (zeroRestarts >= 1 || exhausted()) {
            onFailure?.call(_failureFromResponse(refusal));
            return null;
          }
          zeroRestarts++;
          received = 0;
          resumeToken = null;
          noProgress++;
          lastReceived = 0;
          continue;
        }

        onFailure?.call(_failureFromResponse(refusal));
        if (kDebugMode) {
          print(
              'ApiService: streamed download failed -> ${response.statusCode}');
        }
        return null;
      }

      onFailure?.call(ApiFailure(
        kind: FailureKind.unreachable,
        message: defaultMessageFor(FailureKind.unreachable),
        scope: ApiScope.laptop,
        cause: 'max download attempts reached',
      ));
      return null;
    } catch (e) {
      if (kDebugMode) {
        print('ApiService: streamed download error -> $e');
      }
      onFailure?.call(_failureFromException(e));
    } finally {
      endLaptopTransfer();
      client.close();
    }

    return null;
  }

  static Future<bool> createFolder(
    String? parentPath,
    String folderName,
  ) async {
    try {
      final res = await _pooled
          .post(
            Uri.parse(
              '$_baseUrl/api/v1/files/create-folder',
            ),
            headers: _authHeaders(),
            body: jsonEncode({
              'parent_directory': parentPath ?? '',
              'folder_name': folderName,
            }),
          )
          .timeout(const Duration(seconds: 15));

      if (res.statusCode == 401) {
        await _handleUnauthorized();
        return false;
      }

      if (kDebugMode) {
        print(
          'ApiService: Create folder status -> '
          '${res.statusCode}',
        );

        print(
          'ApiService: Create folder response -> '
          '${res.body}',
        );
      }

      return res.statusCode == 200 || res.statusCode == 201;
    } catch (e) {
      if (kDebugMode) {
        print(
          'ApiService: Create folder error -> $e',
        );
      }

      return false;
    }
  }

  static Future<ApiResult<Map<String, dynamic>>> copyFilesResult({
    required List<String> sourcePaths,
    required String destinationDirectory,
    String conflictResolution = 'rename',
  }) async {
    try {
      final res = await _pooled
          .post(
            Uri.parse(
              '$_baseUrl/api/v1/files/copy',
            ),
            headers: _authHeaders(),
            body: jsonEncode({
              'source_paths': sourcePaths,
              'destination_directory': destinationDirectory,
              'conflict_resolution': conflictResolution,
            }),
          )
          .timeout(const Duration(seconds: 60));

      if (res.statusCode == 401) {
        await _handleUnauthorized();

        return ApiResult<Map<String, dynamic>>.failure(
          _failureFromResponse(res),
        );
      }

      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body);

        if (decoded is Map<String, dynamic>) {
          return ApiResult<Map<String, dynamic>>.success(decoded);
        }

        return ApiResult<Map<String, dynamic>>.error(
          FailureKind.malformedResponse,
          defaultMessageFor(FailureKind.malformedResponse),
          scope: ApiScope.laptop,
          statusCode: res.statusCode,
        );
      }

      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromResponse(res),
      );
    } catch (e) {
      if (kDebugMode) {
        print(
          'ApiService: Copy files error -> $e',
        );
      }

      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromException(e),
      );
    }
  }

  /// Legacy shape. Prefer [copyFilesResult].
  static Future<bool> copyFiles({
    required List<String> sourcePaths,
    required String destinationDirectory,
    String conflictResolution = 'rename',
  }) async {
    final result = await copyFilesResult(
      sourcePaths: sourcePaths,
      destinationDirectory: destinationDirectory,
      conflictResolution: conflictResolution,
    );

    return result.isSuccess;
  }

  static Future<ApiResult<Map<String, dynamic>>> moveFilesResult({
    required List<String> sourcePaths,
    required String destinationDirectory,
    String conflictResolution = 'rename',
  }) async {
    try {
      final res = await _pooled
          .post(
            Uri.parse(
              '$_baseUrl/api/v1/files/move',
            ),
            headers: _authHeaders(),
            body: jsonEncode({
              'source_paths': sourcePaths,
              'destination_directory': destinationDirectory,
              'conflict_resolution': conflictResolution,
            }),
          )
          .timeout(const Duration(seconds: 60));

      if (res.statusCode == 401) {
        await _handleUnauthorized();

        return ApiResult<Map<String, dynamic>>.failure(
          _failureFromResponse(res),
        );
      }

      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body);

        if (decoded is Map<String, dynamic>) {
          return ApiResult<Map<String, dynamic>>.success(decoded);
        }

        return ApiResult<Map<String, dynamic>>.error(
          FailureKind.malformedResponse,
          defaultMessageFor(FailureKind.malformedResponse),
          scope: ApiScope.laptop,
          statusCode: res.statusCode,
        );
      }

      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromResponse(res),
      );
    } catch (e) {
      if (kDebugMode) {
        print(
          'ApiService: Move files error -> $e',
        );
      }

      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromException(e),
      );
    }
  }

  /// Legacy shape. Prefer [moveFilesResult].
  static Future<bool> moveFiles({
    required List<String> sourcePaths,
    required String destinationDirectory,
    String conflictResolution = 'rename',
  }) async {
    final result = await moveFilesResult(
      sourcePaths: sourcePaths,
      destinationDirectory: destinationDirectory,
      conflictResolution: conflictResolution,
    );

    return result.isSuccess;
  }

  static Future<ApiResult<Map<String, dynamic>>> copyOrMoveFiles({
    required List<String> sourcePaths,
    required String destinationDirectory,
    required String operation, // 'copy' or 'move'
    String conflictResolution = 'rename',
  }) async {
    if (operation == 'copy') {
      return copyFilesResult(
        sourcePaths: sourcePaths,
        destinationDirectory: destinationDirectory,
        conflictResolution: conflictResolution,
      );
    } else {
      return moveFilesResult(
        sourcePaths: sourcePaths,
        destinationDirectory: destinationDirectory,
        conflictResolution: conflictResolution,
      );
    }
  }

  static Future<ApiResult<Map<String, double>>> fetchStorageResult() async {
    try {
      final res = await _pooled
          .get(
            Uri.parse(
              '$_baseUrl/api/v1/storage',
            ),
            headers: _authHeaders(),
          )
          .timeout(dataRequestTimeout);

      if (res.statusCode == 401) {
        await _handleUnauthorized();

        return ApiResult<Map<String, double>>.failure(
          _failureFromResponse(res),
        );
      }

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);

        // 0.0, not 512.0. The old fallback invented a 512 GB disk when
        // the laptop did not report one, so the storage card drew a
        // convincing bar for a number nobody measured. If the server
        // sends no total, the UI must show no total.
        return ApiResult<Map<String, double>>.success({
          'usedGb': (data['used_gb'] ?? data['usedGb'] ?? 0.0).toDouble(),
          'totalGb': (data['total_gb'] ?? data['totalGb'] ?? 0.0).toDouble(),
        });
      }

      return ApiResult<Map<String, double>>.failure(
        _failureFromResponse(res),
      );
    } catch (e) {
      if (kDebugMode) {
        print(
          'ApiService: Fetch storage error -> $e',
        );
      }

      return ApiResult<Map<String, double>>.failure(
        _failureFromException(e),
      );
    }
  }

  /// Legacy shape. Prefer [fetchStorageResult].
  static Future<Map<String, double>?> fetchStorage() async {
    final result = await fetchStorageResult();

    return result.isSuccess ? result.data : null;
  }

  static Future<ApiResult<Map<String, PlanInfo>>> fetchPlansResult() async {
    try {
      final res = await _pooled
          .get(Uri.parse('$_onlineBaseUrl/api/v1/plans'))
          .timeout(const Duration(seconds: 10));

      if (res.statusCode != 200) {
        AppLog.w('ApiService', 'Plans request failed: ${res.statusCode}');
        return ApiResult<Map<String, PlanInfo>>.failure(
          _failureFromResponse(res, scope: ApiScope.online),
        );
      }

      final decoded = jsonDecode(res.body);
      final plans = <String, PlanInfo>{};

      if (decoded is Map && decoded['plans'] is List) {
        for (final raw in decoded['plans'] as List) {
          final plan = PlanInfo.fromJson(raw);
          if (plan != null) {
            plans[plan.id] = plan;
          }
        }
      }

      if (plans.containsKey('basic') && plans.containsKey('premium')) {
        return ApiResult<Map<String, PlanInfo>>.success(plans);
      }

      AppLog.w('ApiService', 'Plans response missing a plan or price');
      return ApiResult<Map<String, PlanInfo>>.error(
        FailureKind.malformedResponse,
        defaultMessageFor(
          FailureKind.malformedResponse,
          scope: ApiScope.online,
        ),
        scope: ApiScope.online,
        statusCode: res.statusCode,
      );
    } catch (e) {
      AppLog.w('ApiService', 'Plans request error: $e');
      return ApiResult<Map<String, PlanInfo>>.failure(
        _failureFromException(e, scope: ApiScope.online),
      );
    }
  }

  static Future<ApiResult<Map<String, dynamic>>> fetchSystemInfoResult() async {
    try {
      final res = await _pooled
          .get(
            Uri.parse(
              '$_baseUrl/api/v1/system/info',
            ),
            headers: _authHeaders(),
          )
          .timeout(dataRequestTimeout);

      if (res.statusCode == 401) {
        await _handleUnauthorized();

        return ApiResult<Map<String, dynamic>>.failure(
          _failureFromResponse(res),
        );
      }

      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body);

        if (decoded is Map<String, dynamic>) {
          // The laptop answered on LAN but reports its online sign-in as
          // unavailable (internet down / token refresh inconclusive).
          // Schedule a passive background local renewal so the laptop's
          // online sign-in recovers without blocking this UI fetch.
          if (decoded['online_signin'] == 'unavailable') {
            maybeRenewLocalSessionForCloudOffline();
          }

          return ApiResult<Map<String, dynamic>>.success(decoded);
        }

        return ApiResult<Map<String, dynamic>>.error(
          FailureKind.malformedResponse,
          defaultMessageFor(FailureKind.malformedResponse),
          scope: ApiScope.laptop,
          statusCode: res.statusCode,
        );
      }

      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromResponse(res),
      );
    } catch (e) {
      if (kDebugMode) {
        print(
          'ApiService: Fetch system info error -> $e',
        );
      }

      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromException(e),
      );
    }
  }

  /// Legacy shape. Prefer [fetchSystemInfoResult].
  static Future<Map<String, dynamic>?> fetchSystemInfo() async {
    final result = await fetchSystemInfoResult();

    return result.isSuccess ? result.data : null;
  }

  /// Typed version returning [SystemInfo] model.
  static Future<ApiResult<SystemInfo>> fetchSystemInfoTyped() async {
    final result = await fetchSystemInfoResult();

    if (result.isFailure) {
      return ApiResult<SystemInfo>.failure(result.failure!);
    }

    try {
      final systemInfo = SystemInfo.fromJson(result.data!);
      return ApiResult<SystemInfo>.success(systemInfo);
    } catch (e) {
      if (kDebugMode) {
        print('ApiService: Parse system info error -> $e');
      }
      return ApiResult<SystemInfo>.error(
        FailureKind.malformedResponse,
        defaultMessageFor(FailureKind.malformedResponse),
        scope: ApiScope.laptop,
      );
    }
  }

  static const String _prefsWakeInfo = 'laptop_wake_info';

  /// Power read budget: the server bounds a cold /system/power read at
  /// about 16 s (lid 8 s and wake 16 s in parallel), so 25 s is a ceiling.
  static const Duration _powerReadTimeout = Duration(seconds: 25);

  /// Lid write budget: a write may wait for a read plus read/write/verify
  /// (bounded at about 40 s), so keep 45 s.
  static const Duration _lidWriteTimeout = Duration(seconds: 45);

  /// Session probe budget: the server's no-verdict LAN verification is
  /// capped at 12 s; 20 s leaves margin for that first-verification path.
  static const Duration _localSessionProbeTimeout = Duration(seconds: 20);

  /// Background wake-info refresh failure cooldown.
  static const Duration _wakeInfoFailureCooldown = Duration(minutes: 5);

  @visibleForTesting
  static Duration get powerReadTimeoutForTesting => _powerReadTimeout;

  @visibleForTesting
  static Duration get lidWriteTimeoutForTesting => _lidWriteTimeout;

  @visibleForTesting
  static Duration get localSessionProbeTimeoutForTesting =>
      _localSessionProbeTimeout;

  @visibleForTesting
  static Duration get wakeInfoFailureCooldownForTesting =>
      _wakeInfoFailureCooldown;

  /// The lid choices the laptop understands.
  static const List<String> lidModes = <String>[
    'windows_default',
    'plugged_in',
    'always',
  ];

  /// The reply shown when the laptop cannot be woken.
  static const String wakeNotSupportedMessage =
      'This feature is not supported by your laptop.';

  static Future<ApiResult<Map<String, dynamic>>> fetchPowerSettingsResult({
    bool refresh = false,
  }) async {
    try {
      final uri = Uri.parse('$_baseUrl/api/v1/system/power').replace(
        queryParameters: refresh ? {'refresh': 'true'} : null,
      );

      final res = await _pooled
          .get(uri, headers: _authHeaders())
          .timeout(_powerReadTimeout);

      if (res.statusCode == 401) {
        await _handleUnauthorized();

        return ApiResult<Map<String, dynamic>>.failure(
          _failureFromResponse(res),
        );
      }

      if (res.statusCode == 404) {
        return ApiResult<Map<String, dynamic>>.error(
          FailureKind.unknown,
          'Update My Cloud on your laptop to use these settings.',
          scope: ApiScope.laptop,
          statusCode: res.statusCode,
        );
      }

      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body);

        if (decoded is Map<String, dynamic>) {
          // A successful power read (for example Settings "Check again")
          // clears the background failure cooldown.
          _wakeInfoRetryNotBefore = null;
          _wakeInfoRetryBase = null;
          final wake = decoded['wake'];

          if (wake is Map<String, dynamic>) {
            await _saveWakeInfo(wake);
          }

          return ApiResult<Map<String, dynamic>>.success(decoded);
        }

        return ApiResult<Map<String, dynamic>>.error(
          FailureKind.malformedResponse,
          defaultMessageFor(FailureKind.malformedResponse),
          scope: ApiScope.laptop,
          statusCode: res.statusCode,
        );
      }

      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromResponse(res),
      );
    } on TimeoutException catch (e) {
      return ApiResult<Map<String, dynamic>>.failure(
        ApiFailure(
          kind: FailureKind.unavailable,
          message: 'The laptop took too long to answer. Try again.',
          scope: ApiScope.laptop,
          cause: e,
        ),
      );
    } catch (e) {
      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromException(e),
      );
    }
  }

  /// D56: how long a successful background wake-info refresh keeps
  /// the saved details considered fresh. The laptop's wake details
  /// (active NIC's MAC and broadcast address) only change when the
  /// laptop switches Wi-Fi/Ethernet or moves to another network, so
  /// refreshing them every 10 seconds - once per system-info poll -
  /// only burned requests.
  static const Duration _wakeInfoRefreshInterval = Duration(minutes: 5);

  static DateTime? _wakeInfoRefreshedAt;

  static String? _wakeInfoRefreshedBase;

  static Future<void>? _wakeInfoRefreshFuture;

  static DateTime? _wakeInfoRetryNotBefore;

  static String? _wakeInfoRetryBase;

  /// Resets the background wake-info throttle/cooldown state between tests.
  @visibleForTesting
  static void resetWakeInfoStateForTesting() {
    _wakeInfoRefreshedAt = null;
    _wakeInfoRefreshedBase = null;
    _wakeInfoRefreshFuture = null;
    _wakeInfoRetryNotBefore = null;
    _wakeInfoRetryBase = null;
  }

  /// Refreshes the saved wake details in the background. Errors are
  /// ignored: the previously saved details stay.
  ///
  /// Throttled: the first call (or one after a longer gap, or after
  /// the laptop address changed) fetches /system/power; calls inside
  /// the throttle window return without any request. Refreshes are
  /// also collapsed, so overlapping callers share one fetch.
  static Future<void> refreshSavedWakeInfo() async {
    // Nothing to fetch while resolution says the phone is offline;
    // whatever wake info is saved keeps being used.
    if (!isConnected) return;

    // A different base URL means a different laptop or path (LAN <->
    // tunnel): clear a failure cooldown recorded for the old address.
    if (_wakeInfoRetryBase != null && _wakeInfoRetryBase != _baseUrl) {
      _wakeInfoRetryNotBefore = null;
      _wakeInfoRetryBase = null;
    }

    // Overlapping callers share the request already in flight.
    final inFlight = _wakeInfoRefreshFuture;
    if (inFlight != null) return inFlight;

    // After a failure, do not retry on every 45 s Home tick; wait for
    // the cooldown, a base-URL change, or a manual power refresh.
    final retryNotBefore = _wakeInfoRetryNotBefore;
    if (retryNotBefore != null && DateTime.now().isBefore(retryNotBefore)) {
      return;
    }

    final refreshedAt = _wakeInfoRefreshedAt;
    final refreshedBase = _wakeInfoRefreshedBase;

    final isFresh = refreshedAt != null &&
        // A different base URL means a different laptop or a different
        // path to it (LAN <-> tunnel); its wake details are unknown.
        refreshedBase == _baseUrl &&
        DateTime.now().difference(refreshedAt) < _wakeInfoRefreshInterval;

    if (isFresh) return;

    return _wakeInfoRefreshFuture ??= _refreshSavedWakeInfoNow();
  }

  static Future<void> _refreshSavedWakeInfoNow() async {
    try {
      final result = await fetchPowerSettingsResult();

      if (result.isSuccess) {
        _wakeInfoRefreshedAt = DateTime.now();
        _wakeInfoRefreshedBase = _baseUrl;
        _wakeInfoRetryNotBefore = null;
        _wakeInfoRetryBase = null;
      } else {
        _wakeInfoRetryNotBefore =
            DateTime.now().add(_wakeInfoFailureCooldown);
        _wakeInfoRetryBase = _baseUrl;
      }
    } catch (_) {
      // Keep what was saved and back off before the next automatic try.
      _wakeInfoRetryNotBefore = DateTime.now().add(_wakeInfoFailureCooldown);
      _wakeInfoRetryBase = _baseUrl;
    } finally {
      _wakeInfoRefreshFuture = null;
    }
  }

  static Future<ApiResult<Map<String, dynamic>>> setLidModeResult(
    String mode,
  ) async {
    try {
      final res = await _pooled
          .post(
            Uri.parse('$_baseUrl/api/v1/system/power/lid'),
            headers: _authHeaders(),
            body: jsonEncode({'mode': mode}),
          )
          .timeout(_lidWriteTimeout);

      if (res.statusCode == 401) {
        await _handleUnauthorized();

        return ApiResult<Map<String, dynamic>>.failure(
          _failureFromResponse(res),
        );
      }

      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body);

        if (decoded is Map<String, dynamic> &&
            decoded['lid'] is Map<String, dynamic>) {
          return ApiResult<Map<String, dynamic>>.success(
            decoded['lid'] as Map<String, dynamic>,
          );
        }

        return ApiResult<Map<String, dynamic>>.error(
          FailureKind.malformedResponse,
          defaultMessageFor(FailureKind.malformedResponse),
          scope: ApiScope.laptop,
          statusCode: res.statusCode,
        );
      }

      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromResponse(res),
      );
    } on TimeoutException catch (e) {
      return ApiResult<Map<String, dynamic>>.failure(
        ApiFailure(
          kind: FailureKind.unavailable,
          message: 'The laptop took too long to answer. Try again.',
          scope: ApiScope.laptop,
          cause: e,
        ),
      );
    } catch (e) {
      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromException(e),
      );
    }
  }

  static Future<ApiResult<Map<String, dynamic>>> restartLaptopServer() async {
    try {
      final res = await _pooled
          .post(
            Uri.parse('$_baseUrl/api/v1/system/restart'),
            headers: _authHeaders(),
          )
          .timeout(const Duration(seconds: 30));

      if (res.statusCode == 401) {
        await _handleUnauthorized();

        return ApiResult<Map<String, dynamic>>.failure(
          _failureFromResponse(res),
        );
      }

      if (res.statusCode == 202 || res.statusCode == 200) {
        final decoded = res.body.isEmpty ? null : jsonDecode(res.body);

        return ApiResult<Map<String, dynamic>>.success(
          decoded is Map<String, dynamic> ? decoded : <String, dynamic>{},
        );
      }

      if (res.statusCode == 404) {
        return ApiResult<Map<String, dynamic>>.error(
          FailureKind.notFound,
          'Update My Cloud on your laptop to restart it from here.',
          scope: ApiScope.laptop,
          statusCode: res.statusCode,
        );
      }

      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromResponse(res),
      );
    } catch (e) {
      return ApiResult<Map<String, dynamic>>.failure(
        _failureFromException(e),
      );
    }
  }

  static Future<void> _saveWakeInfo(Map<String, dynamic> wake) async {
    try {
      final prefs = await SharedPreferences.getInstance();

      await prefs.setString(_prefsWakeInfo, jsonEncode(wake));
    } catch (_) {
      // Saving is best effort.
    }
  }

  /// The wake details the laptop last reported, or null if the app
  /// has never checked.
  static Future<Map<String, dynamic>?> loadSavedWakeInfo() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsWakeInfo);

      if (raw == null) return null;

      final decoded = jsonDecode(raw);

      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// Sends the Wake-on-LAN signal using the saved details.
  ///
  /// Returns the message to show. The signal only works when the
  /// phone is on the same network as the laptop, and the laptop is
  /// asleep (not shut down).
  static Future<String> sendWakeSignal() async {
    final wake = await loadSavedWakeInfo();

    if (wake == null) {
      return 'Connect to your laptop once so My Cloud can check '
          'whether it can be woken.';
    }

    final status = wake['status']?.toString();

    if (status == 'not_allowed') {
      return 'Windows has not allowed your laptop to be woken. '
          'See Settings > Laptop power.';
    }

    if (status != 'ready') {
      return wakeNotSupportedMessage;
    }

    final mac = wake['mac']?.toString() ?? '';
    final macBytes = <int>[];

    for (final part in mac.split(':')) {
      final value = int.tryParse(part, radix: 16);

      if (value == null) break;

      macBytes.add(value);
    }

    if (macBytes.length != 6) {
      return wakeNotSupportedMessage;
    }

    // Magic packet: 6 x 0xFF, then the MAC 16 times.
    final packet = <int>[];

    for (var i = 0; i < 6; i++) {
      packet.add(0xFF);
    }

    for (var i = 0; i < 16; i++) {
      packet.addAll(macBytes);
    }

    final targets = <InternetAddress>[
      InternetAddress('255.255.255.255'),
    ];

    final broadcast = InternetAddress.tryParse(
      wake['broadcast']?.toString() ?? '',
    );

    if (broadcast != null &&
        broadcast.type == InternetAddressType.IPv4 &&
        broadcast.address != '255.255.255.255') {
      targets.add(broadcast);
    }

    RawDatagramSocket? socket;

    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;

      var sent = 0;

      for (var round = 0; round < 3; round++) {
        for (final target in targets) {
          for (final port in const <int>[9, 7]) {
            sent += socket.send(packet, target, port) > 0 ? 1 : 0;
          }
        }

        await Future<void>.delayed(const Duration(milliseconds: 300));
      }

      if (sent == 0) {
        return 'Could not send the wake signal. Make sure your phone is '
            'on the same Wi-Fi as your laptop.';
      }

      return 'Wake signal sent. If your phone is on the same Wi-Fi as '
          'your laptop, it should be back in about 30 seconds.';
    } catch (e) {
      AppLog.w('ApiService', 'F6: wake signal failed: $e');

      return 'Could not send the wake signal. Make sure your phone is '
          'on the same Wi-Fi as your laptop.';
    } finally {
      socket?.close();
    }
  }

  static Future<LaptopReactivateResult> reactivateLaptop() async {
    try {
      final res = await _pooled
          .post(
            Uri.parse(
              '$_baseUrl/api/v1/system/reactivate',
            ),
            headers: _authHeaders(),
          )
          .timeout(const Duration(seconds: 15));

      if (res.statusCode == 401) {
        await _handleUnauthorized();
        return const LaptopReactivateResult(
          success: false,
          message: 'Your session has expired. Please log in again.',
        );
      }

      if (res.statusCode == 200) {
        return LaptopReactivateResult(
          success: true,
          message: _safeDetail(
            res.body,
            fallback: 'This laptop has been reactivated.',
          ),
        );
      }

      // 403 (Basic limit full), 404 (not registered), 409 (could not
      // reactivate) and 503 all carry a safe "detail" message from
      // the laptop; surface it verbatim.
      return LaptopReactivateResult(
        success: false,
        message: _safeDetail(
          res.body,
          fallback: 'Unable to reactivate this laptop. Please try again.',
        ),
      );
    } catch (e) {
      if (kDebugMode) {
        print(
          'ApiService: Reactivate laptop error -> $e',
        );
      }

      return const LaptopReactivateResult(
        success: false,
        message: 'Could not reach your laptop. Please try again.',
      );
    }
  }

  static Future<bool> renameFile(
    String oldPath,
    String newName,
  ) async {
    try {
      final res = await _pooled
          .post(
            Uri.parse(
              '$_baseUrl/api/v1/files/rename',
            ),
            headers: _authHeaders(),
            body: jsonEncode({
              'old_path': oldPath,
              'new_name': newName,
            }),
          )
          .timeout(const Duration(seconds: 15));

      if (res.statusCode == 401) {
        await _handleUnauthorized();
        return false;
      }

      return res.statusCode == 200;
    } catch (e) {
      if (kDebugMode) {
        print(
          'ApiService: Rename error -> $e',
        );
      }

      return false;
    }
  }

  static Future<bool> deleteFile({
    required String path,
  }) async {
    try {
      final res = await _pooled
          .delete(
            Uri.parse(
              '$_baseUrl/api/v1/files/delete',
            ),
            headers: _authHeaders(),
            body: jsonEncode({
              'target_path': path,
            }),
          )
          .timeout(const Duration(seconds: 15));

      if (res.statusCode == 401) {
        await _handleUnauthorized();
        return false;
      }

      if (kDebugMode) {
        print(
          'ApiService: Delete status -> '
          '${res.statusCode}',
        );

        print(
          'ApiService: Delete response -> '
          '${res.body}',
        );
      }

      return res.statusCode == 200;
    } catch (e) {
      if (kDebugMode) {
        print(
          'ApiService: Delete error -> $e',
        );
      }

      return false;
    }
  }
}

/// What the laptop said about a preview request.
enum PreviewAccess {
  /// The laptop will serve it.
  allowed,

  /// Refused because the current plan does not include it.
  planLimit,

  /// The laptop has no preview for this file type (415).
  unsupported,

  /// Refused for any other reason, or unreachable.
  failed,
}

/// The start of a text file, as shown by the viewer (F1).
class PreviewText {
  const PreviewText({required this.text, required this.truncated});

  final String text;

  /// True when the file is longer than what was read.
  final bool truncated;
}

/// One plan as described by the online service (F8 / D26).
/// A null limit means the plan has no limit.
class PlanInfo {
  const PlanInfo({
    required this.id,
    required this.priceNgn,
    required this.billing,
    this.uploadLimitPerDay,
    this.downloadLimitPerDay,
    this.laptopLimit,
  });

  final String id;
  final int priceNgn;

  /// 'one_time' or 'monthly'.
  final String billing;

  final int? uploadLimitPerDay;
  final int? downloadLimitPerDay;
  final int? laptopLimit;

  bool get isMonthly => billing == 'monthly';

  /// For example "₦499" or "₦1,500".
  String get priceLabel {
    final digits = priceNgn.toString();
    final out = StringBuffer();
    for (var i = 0; i < digits.length; i++) {
      if (i > 0 && (digits.length - i) % 3 == 0) {
        out.write(',');
      }
      out.write(digits[i]);
    }
    return '₦$out';
  }

  static int? _int(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v);
    return null;
  }

  /// Null when the entry has no id or no positive price.
  static PlanInfo? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final price = _int(raw['price_ngn']);
    if (id is! String || id.isEmpty || price == null || price <= 0) {
      return null;
    }
    final billing = raw['billing'];
    return PlanInfo(
      id: id,
      priceNgn: price,
      billing: billing is String ? billing : '',
      uploadLimitPerDay: _int(raw['upload_limit_per_day']),
      downloadLimitPerDay: _int(raw['download_limit_per_day']),
      laptopLimit: _int(raw['laptop_limit']),
    );
  }
}

// ------------------------------------------------------------
// CLOUD SAVE TYPES (F10)
// ------------------------------------------------------------

/// Internal result of the export transport resolution.
class _ExportResolution {
  const _ExportResolution(this.base, this.support);

  final String? base;
  final ExportSupport support;
}

/// Internal result of one export health probe.
class _ExportProbe {
  const _ExportProbe(this.support, {this.lanExport = false});

  final ExportSupport support;

  /// True when the laptop advertises "lan" in export_transports.
  final bool lanExport;
}

/// Whether the laptop can do a cloud save right now.
enum ExportSupport {
  /// Reachable through LAN, relay or tunnel and advertises "exports".
  supported,

  /// No usable export transport (LAN, relay or tunnel) is available.
  noRemoteAccess,

  /// Reachable, but the laptop app is older than cloud saves.
  laptopNeedsUpdate,

  /// Could not reach the laptop through LAN, relay or tunnel.
  unreachable,
}

/// Result of asking the laptop to start a cloud save.
class ExportStart {
  const ExportStart.started(this.jobId)
      : message = null,
        code = null,
        statusCode = null;

  const ExportStart.failed(this.message, {this.code, this.statusCode})
      : jobId = null;

  final String? jobId;
  final String? message;
  final String? code;
  final int? statusCode;
}

/// One reading of a cloud save's state on the laptop.
class ExportJobStatus {
  const ExportJobStatus({
    required this.status,
    this.sentBytes = 0,
    this.totalBytes = -1,
    this.errorCode,
    this.message,
    this.jobId,
    this.provider,
    this.fileName,
  });

  /// The laptop has no such job (404).
  const ExportJobStatus.missing() : this(status: 'missing');

  /// The laptop session ended (401).
  const ExportJobStatus.signedOut() : this(status: 'signed_out');

  factory ExportJobStatus.fromJson(Map<String, dynamic> json) {
    final sent = json['sent_bytes'];
    final total = json['total_bytes'];
    return ExportJobStatus(
      status: json['status']?.toString() ?? 'unknown',
      sentBytes: sent is num ? sent.toInt() : 0,
      totalBytes: total is num ? total.toInt() : -1,
      errorCode: json['error_code']?.toString(),
      message: json['message']?.toString(),
      jobId: json['job_id']?.toString(),
      provider: json['provider']?.toString(),
      fileName: json['file_name']?.toString(),
    );
  }

  /// queued, running, done, failed, cancelled (from the laptop), or
  /// missing / signed_out (from this phone).
  final String status;
  final int sentBytes;
  final int totalBytes;
  final String? errorCode;
  final String? message;

  /// F10 Phase 3. Filled in when the laptop sends them (always for
  /// listExports).
  final String? jobId;
  final String? provider;
  final String? fileName;
}

/// Thrown when a tunnel E2E response is missing the encryption marker.
class TunnelE2eException implements Exception {
  final String message;

  const TunnelE2eException(this.message);

  @override
  String toString() => 'TunnelE2eException: $message';
}

/// Host-scoped tunnel E2E client.
///
/// The same pooled client carries laptop and online-backend requests,
/// and `/api/v1/devices` exists on both authorities. Scoping every
/// decision to the laptop's tunnel host is what stops the key-fetch
/// call itself from being encrypted — and from being sent to the
/// wrong authority.
class _TunnelE2eClient extends http.BaseClient {
  _TunnelE2eClient(this._inner);

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final key = ApiService._tunnelE2EKey;
    final host = ApiService._tunnelE2eHost;

    final scoped = key != null &&
        host != null &&
        request.url.host == host &&
        ApiService._isTunnelE2ePath(request.url.path);

    // Multipart uploads are outside the E2E scope by design: they must
    // not be JSON-encoded or buffered into one GCM message.
    if (!scoped || request is! http.Request) {
      return _inner.send(request);
    }

    final plaintext = request.bodyBytes;

    final response = await _sendEncrypted(request, plaintext, key);

    // Epoch mismatch: the laptop rotated its key (a new Quick Tunnel
    // URL) and could not decrypt this request. Re-read the device list
    // once and retry exactly once.
    if (response.statusCode == 400 &&
        response.headers['x-jcloud-error'] == 'tunnel_e2e_decrypt_failed' &&
        plaintext.isNotEmpty &&
        await ApiService._refreshTunnelE2eKey()) {
      final retryKey = ApiService._tunnelE2EKey;

      if (retryKey != null && !_sameKey(retryKey, key)) {
        return _sendEncrypted(_clone(request, plaintext), plaintext, retryKey);
      }
    }

    return response;
  }

  Future<http.StreamedResponse> _sendEncrypted(
    http.Request request,
    Uint8List plaintext,
    Uint8List key,
  ) async {
    request.headers['X-JCloud-E2E'] = 'v1';

    final cipher = ApiService._tunnelCipherFor(key);

    if (plaintext.isNotEmpty) {
      request.bodyBytes = cipher.encrypt(plaintext);
    }

    final response = await _inner.send(request);
    final bytes = Uint8List.fromList(await response.stream.toBytes());
    final marked = response.headers['x-jcloud-e2e'] == 'v1';

    if (!marked) {
      // Downgrade protection: once the laptop has published a key for
      // this host, a successful plaintext answer for a scoped path
      // means the marker was stripped in transit.
      if (response.statusCode >= 200 && response.statusCode < 300) {
        throw const TunnelE2eException(
          'Tunnel E2E response was not encrypted.',
        );
      }

      return _rebuild(response, bytes, response.headers);
    }

    final decrypted = cipher.decrypt(bytes);

    final headers = Map<String, String>.from(response.headers)
      ..remove('x-jcloud-e2e')
      ..remove('content-encoding')
      ..['content-length'] = decrypted.length.toString();

    return _rebuild(response, decrypted, headers);
  }

  http.StreamedResponse _rebuild(
    http.StreamedResponse response,
    List<int> bytes,
    Map<String, String> headers,
  ) {
    return http.StreamedResponse(
      Stream<List<int>>.value(bytes),
      response.statusCode,
      headers: headers,
      request: response.request,
      reasonPhrase: response.reasonPhrase,
    );
  }

  http.Request _clone(http.Request original, Uint8List body) {
    final headers = Map<String, String>.from(original.headers)
      ..remove('content-length')
      ..remove('Content-Length');

    return http.Request(original.method, original.url)
      ..headers.addAll(headers)
      ..followRedirects = original.followRedirects
      ..maxRedirects = original.maxRedirects
      ..persistentConnection = original.persistentConnection
      ..bodyBytes = body;
  }

  bool _sameKey(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;

    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }

    return true;
  }
}
