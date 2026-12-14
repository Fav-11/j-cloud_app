import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting, debugPrint, kDebugMode;
import 'package:http/http.dart' as http;

import 'api_service.dart';
import 'online_service.dart';
import 'paired_laptop_device_id.dart';
import 'phone_device_identity.dart';
import 'relay_e2e.dart';
import 'relay_tls_trust.dart';

/// Per-envelope relay trace gate (Finding C-3).
///
/// Every traced line interpolates the chunk length, so on a busy
/// transfer the string building alone cost more than the payload copy
/// it was describing. Off by default; turn it on for a diagnosis
/// session with `--dart-define=RELAY_TRACE=true` in a debug build.
const bool _relayTraceEnabled = bool.fromEnvironment('RELAY_TRACE');

/// Relay diagnostics: no-ops unless the build is debug AND the owner
/// enabled the trace define.
void _relayTrace(String message) {
  if (kDebugMode && _relayTraceEnabled) {
    debugPrint(message);
  }
}

/// RelayService (R-15) — phone side of the J-Cloud Relay.
///
/// When the laptop has no Cloudflare tunnel URL but is online, the
/// phone reaches it through the J-Cloud relay instead:
///
///   1. POST /api/v1/relay/sessions  (role=phone, this device + laptop)
///   2. POST /api/v1/relay/sessions/{id}/token  → single-use token
///   3. TLS connect to the relay, MSG_AUTH {"relay_token": ...}
///   4. Bridge HTTP calls over the relay (JCR1 frames, spec §9).
///
/// MSG_TRANSPORT payloads carry a tiny multiplexing envelope so many
/// requests share the single authenticated relay connection (the relay
/// pairs exactly one phone + one laptop connection per session):
///
///     u8  type      0=DATA  1=HALF_CLOSE  2=ABORT
///     u32 stream_id (big-endian, chosen here)
///     u16 length    (big-endian)
///     data          <length> bytes (empty for HALF_CLOSE/ABORT)
///
/// Each phone request becomes one stream: request bytes as DATA, then
/// HALF_CLOSE. The laptop bridges the stream to its local server and
/// streams the response back as DATA frames until HALF_CLOSE.
///
/// The result is exposed to ApiService as a plain local base URL
/// (`http://127.0.0.1:<port>`) backed by a loopback HTTP server, so
/// every existing `http.get('$_baseUrl/…')` call works unchanged.
class RelayService {
  RelayService._();

  static RelayService? _instance;

  static RelayService get instance => _instance ??= RelayService._();

  // JCR1 frame constants (spec §9).
  static const int _msgTransport = 0x02;
  static const int _maxTransportPayload = 65535;

  // Largest PLAINTEXT chunk we encrypt into one DATA envelope. The
  // E2E overhead (29 bytes) plus the 7-byte mux header must stay under
  // the u16 envelope length field and the MSG_TRANSPORT frame limit.
  // Mirrors relay_client.py's _MAX_MUX_PAYLOAD; sending the whole body
  // as one envelope silently wraps the u16 length above ~64 KiB and
  // hangs large uploads (mux chunk fix).
  static const int _maxDataPlaintext = 60000;

  // Mux envelope constants (shared contract with the laptop client).
  static const int _muxData = 0x00;
  static const int _muxHalfClose = 0x01;
  static const int _muxAbort = 0x02;

  Socket? _socket;
  HttpServer? _proxyServer;
  String? _relaySessionId;
  String? _relayHost;
  int? _relayPort;

  /// F-1: expected SHA-256 of the relay certificate's DER (lowercase
  /// hex), delivered in the authenticated session-creation response
  /// together with the relay address it belongs to. This is a FALLBACK
  /// for a self-signed relay: when null, the connection relies on
  /// standard chain + hostname validation only, and an untrusted
  /// certificate is still refused. It is never "accept anything".
  String? _relayFingerprint;

  /// Per-session E2E traffic key (relay security fix #1). Received in
  /// the token-mint response from the online backend; every mux DATA
  /// payload between the phone and the laptop is AES-256-GCM under it
  /// so the relay only ever sees ciphertext. Null → tunnel does not
  /// start (fail closed).
  RelayE2eCipher? _e2eCipher;

  // ------------------------------------------------------------------
  // Pairing-reliability state (P0 fix set)
  // ------------------------------------------------------------------

  /// In-flight initialization mutex: concurrent `_ensure()` callers
  /// share one initialization, so no duplicate session can be created
  /// by a request burst.
  Completer<String?>? _initFlight;

  /// Guards against `shutdown()` racing an in-flight `_ensure()`: every
  /// full teardown bumps this; a mid-flight initialization aborts (and
  /// cleans its own resources) when the generation it started under no
  /// longer matches.
  int _generation = 0;

  /// Pairing re-auths already consumed on the CURRENT session (0â€“3).
  /// A fresh session resets this; a confirmed pairing resets it; the
  /// fourth pairing attempt without a partner stops reusing.
  int _pairingRetries = 0;

  /// Total pairing attempts allowed per session: the first one plus at
  /// most three re-auths, all inside the original session TTL.
  static const int _maxPairingAttempts = 4;

  /// Per-attempt pairing-ack budget: how long to wait for the laptop to
  /// join (status polling / tunnel probe) before declaring this round
  /// over. Backed by the relay's own pairing window (~30 s).
  static const Duration _pairingAckBudget = Duration(seconds: 45);

  /// Bounded status-poll interval with mild growth.
  static const Duration _ackPollInterval = Duration(milliseconds: 2500);
  static const Duration _ackPollIntervalMax = Duration(seconds: 4);

  /// Upper bound we allow for the relay's server-provided
  /// `retry_after_seconds` (defensive: never wait on a huge value).
  static const int _maxRetryAfterSeconds = 30;

  /// The last MSG_REJECT this connection received (parsed), null when
  /// none. Reusable reasons (pairing_timeout / pairing_failed) keep the
  /// session alive for a re-auth; anything else is terminal.
  String? _lastRejectReason;
  int? _lastRejectRetryAfterSeconds;

  /// True once the pairing was CONFIRMED (ack polling succeeded).
  /// A transport loss after this point is terminal for the session:
  /// the backend would keep reporting 'established' while the relay
  /// actually waits for a laptop that has already left, so a reconnect
  /// needs a fresh session rather than a re-auth.
  bool _sessionEstablished = false;

  /// When the current relay session expires (backend: expires_at, or
  /// created_at + 600 s). Naive backend UTC stamps, parsed with
  /// [parseBackendUtc] so they are never mistaken for device-local time.
  DateTime? _sessionExpiresAt;

  /// Application-level NAT keep-alive (see _connect): a tiny mux ABORT
  /// for an unknown stream every interval — a no-op for the laptop and
  /// the relay, but enough traffic to keep mobile NAT mappings open.
  /// Started ONLY while a session is confirmed established; cancelled by
  /// every teardown path.
  Timer? _keepAliveTimer;

  /// Heartbeat cadence: aggressive mobile gateways commonly evict idle
  /// UDP/TCP mappings after ~200-300 s; two minutes is comfortably
  /// under that and still negligible traffic (~7 tiny frames/h).
  static const Duration _keepAliveInterval = Duration(seconds: 120);

  /// The exact trust decision `_connect` hands to `onBadCertificate`.
  ///
  /// Standard chain + hostname validation has ALREADY failed when this
  /// runs. With no pin there is no fallback authority, so the answer is
  /// false — a CA-validated relay never reaches here at all, and an
  /// untrusted certificate is refused rather than silently accepted.
  @visibleForTesting
  static bool relayTrustDecision(X509Certificate cert, String? pin) =>
      pin == null ? false : RelayTlsTrust.acceptBadCertificate(cert, pin);

  /// Stream id used exclusively by heartbeats. Real requests pick ids
  /// starting at 0 and counting up, so the heartbeat id is far out of
  /// the way; the laptop pops an unknown id → no-op.
  static const int _keepAliveStreamId = 0x7FFFFF00;

  bool get isActive => _socket != null && _proxyServer != null;

  /// TESTING SEAM: when non-null, [ensureRelayBaseUrl] answers with this
  /// value instead of opening a real relay session (which needs a socket,
  /// a live backend and a paired laptop). Production never assigns it, so
  /// the real tunnel path is the only one that ever runs on a device.
  @visibleForTesting
  static Future<String?> Function()? ensureRelayBaseUrlForTesting;

  /// TESTING SEAM: when non-null, [shutdown] delegates here instead of
  /// tearing down a real tunnel, so a test can observe teardown ordering
  /// (and prove the tunnel was deliberately LEFT UP) with no live session.
  @visibleForTesting
  static Future<void> Function()? shutdownForTesting;

  /// Returns a base URL that routes through the relay tunnel, or null
  /// when relay access is not possible (offline, no laptop, backend
  /// refused, Premium required…).
  static Future<String?> ensureRelayBaseUrl() async {
    final override = ensureRelayBaseUrlForTesting;

    if (override != null) return override();

    try {
      return await instance._ensure();
    } catch (e) {
      return null;
    }
  }

  /// Tears the tunnel down (app going offline / switching networks).
  static Future<void> shutdown() async {
    final override = shutdownForTesting;

    if (override != null) return override();

    await instance._shutdown();
  }

  // ------------------------------------------------------------------
  // Setup
  // ------------------------------------------------------------------

  Future<String?> _ensure() async {
    // In-flight initialization mutex (P0 #1): callers that overlap share
    // ONE initialization, so duplicate relay connections and duplicate
    // session creation cannot happen. The completer is both the lock and
    // the shared result; it is released on BOTH the success and the
    // failure path (finally below), and only when this flight is still
    // the registered one (a concurrent shutdown may have swapped state).
    final inFlight = _initFlight;

    if (inFlight != null) {
      return inFlight.future;
    }

    final flight = Completer<String?>();
    _initFlight = flight;

    try {
      final result = await _ensureLocked();

      flight.complete(result);

      return result;
    } catch (error, stackTrace) {
      // Shared callers see the same failure instead of each starting a
      // private initialization cascade.
      flight.completeError(error, stackTrace);
      rethrow;
    } finally {
      if (identical(_initFlight, flight)) {
        _initFlight = null;
      }
    }
  }

  /// Real initialization. Runs while the mutex is held.
  Future<String?> _ensureLocked() async {
    if (isActive) {
      return 'http://127.0.0.1:${_proxyServer!.port}';
    }

    final generation = _generation;

    // A shutdown() racing this initialization must never leave half
    // installed state behind: every await below is followed by a
    // generation check.
    bool shutdownHappened() => _generation != generation;

    final token = await OnlineService.getToken();

    if (token == null || token.isEmpty || shutdownHappened()) {
      return null;
    }

    final laptopDeviceId = await _findLaptopDeviceId(token);

    if (laptopDeviceId == null || shutdownHappened()) {
      return null;
    }

    final phoneDeviceId = await _ensurePhoneDeviceId(token);

    // SESSION REUSE (P0 #2): whenever a session is still known and its
    // connection context survived (host + port + TLS pin), re-auth THAT
    // session instead of creating another one. This is what turns "3
    // new sessions per 80 s under bad connectivity" into one long-lived
    // session the laptop can still discover and pair.
    // A session is reusable while its address survives. The pin is NOT
    // part of this test: a CA-validated relay legitimately has no pin
    // (see _connect), and refusing to reuse would create a new session
    // on every reconnect - the exact churn this fix removes.
    final canReuse = _relaySessionId != null &&
        _relayHost != null &&
        _relayPort != null;

    if (!canReuse) {
      // 1. Create the relay session (phone role).
      final created = await _postOnline(
        token,
        '/api/v1/relay/sessions',
        {
          'role': 'phone',
          'device_id': phoneDeviceId,
          'peer_device_id': laptopDeviceId,
        },
      );

      if (created == null || created.statusCode != 200) {
        return null;
      }

      final session = jsonDecode(created.body) as Map<String, dynamic>;

      final relayHost = session['relay_host']?.toString() ?? '';
      final relayPort = session['relay_port'];

      // F-1: the TLS pin must arrive in the same authenticated response
      // that told us where the relay is. Without it we do not connect —
      // silently trusting any certificate is no longer an option.
      final relayFingerprint = RelayTlsTrust.normalizeFingerprint(
        session['relay_tls_fingerprint']?.toString(),
      );

      final sessionId = session['relay_session_id']?.toString();

      // Only the ADDRESS is mandatory. relayFingerprint may legitimately
      // be absent when the relay presents a CA-issued certificate
      // (standard validation covers it), so it must not gate the session
      // here - requiring it made every session unusable and was the
      // direct cause of the session churn.
      if (relayHost.isEmpty ||
          relayPort is! num ||
          sessionId == null) {
        // Unusable response for a session THAT EXISTS server-side: park
        // the id so the cleanup path deletes the orphan (the laptop must
        // never poll a dead entry). _shutdown() is 404-safe on backends
        // that predate the DELETE endpoint.
        _relaySessionId = sessionId;
        await _shutdown();
        return null;
      }

      _relaySessionId = sessionId;
      _relayHost = relayHost;
      _relayPort = relayPort.toInt();
      _relayFingerprint = relayFingerprint;
      _sessionExpiresAt = parseBackendUtc(session['expires_at']?.toString());
      _sessionEstablished = false;
      _pairingRetries = 0;
    }

    // ------------------------------------------------------------------
    // 2-4: connect + authenticate, then WAIT for real pairing.
    //
    // The relay's pairing window is ~30 s, the laptop's discovery can
    // take longer, and a rejected pairing (pairing_timeout /
    // pairing_failed) leaves the session perfectly valid — so a
    // rejection means RE-MINT a token for the SAME session and try
    // again, never a fresh session. Bounded: at most 3 re-auths and
    // never past the original session TTL; permanent authorization
    // failures (Premium/device/session revoked) are never retried.
    // ------------------------------------------------------------------
    final expiresAt = _sessionExpiresAt;

    var attempt = _pairingRetries;

    while (true) {
      attempt++;

      // TTL guard: everything (mint → TLS connect → pairing window)
      // must stay meaningful inside the ORIGINAL 600 s session TTL.
      final remaining = expiresAt == null
          ? const Duration(seconds: 600)
          : expiresAt.difference(DateTime.now().toUtc());

      if (remaining < const Duration(seconds: 20)) {
        // Session practically spent: clean it up (DELETE) and let the
        // next call start with a fresh session.
        await _shutdown();
        return null;
      }

      final canRetry = attempt < _maxPairingAttempts;

      // A re-auth must not inherit the PREVIOUS attempt's reject.
      _lastRejectReason = null;
      _lastRejectRetryAfterSeconds = null;

      // 2. Mint a FRESH single-use token (per attempt — tokens are
      // single-use; and reuse-after-ack would mint a wrong-role token).
      final minted = await _mintPhoneToken(token, phoneDeviceId);

      if (minted == null || shutdownHappened()) {
        // Mint failures are authorization failures (Premium lost,
        // device revoked, session expired/revoked) — never retryable.
        await _shutdown();
        return null;
      }

      _e2eCipher = RelayE2eCipher.forKey(minted.e2eKey);

      // 3. TLS connect + MSG_AUTH. Socket/TLS/handshake failures are
      // transport-level: same-session reauth if attempts remain.
      bool connected;

      try {
        connected = await _connect(minted.relayToken);
      } catch (_) {
        connected = false;
      }

      if (!connected || shutdownHappened()) {
        if (canRetry && !shutdownHappened()) {
          _pairingRetries = attempt;

          await Future<void>.delayed(const Duration(seconds: 1));
          continue;
        }

        await _shutdown();
        return null;
      }

      // 4. Pairing acknowledgement: wait until the backend actually
      // reports 'established' (or the tunnel probe answers) instead of
      // assuming the tunnel works because the session was created.
      final outcome = await _awaitPairingAck(expiresAt: expiresAt);

      if (outcome == _PairingAckOutcome.established) {
        // Session now live: reset the re-auth budget for any future
        // reconnects this session may still need.
        _pairingRetries = 0;
        _sessionEstablished = true;

        // NAT keep-alive for the LIVE tunnel (established only): tiny
        // mux ABORT heartbeats every two minutes. See _connect for why
        // dart:io cannot do TCP-layer SO_KEEPALIVE here.
        _startKeepAlive();

        final server = _proxyServer;

        if (server == null || shutdownHappened()) {
          await _shutdown();
          return null;
        }

        return 'http://127.0.0.1:${server.port}';
      }

      if (outcome == _PairingAckOutcome.rejectedPermanent ||
          outcome == _PairingAckOutcome.sessionDead) {
        // device revoked / Premium lost / session expired: this session
        // cannot ever pair — full cleanup including backend delete.
        await _shutdown();
        return null;
      }

      // rejectedReusable (pairing_timeout / pairing_failed) and
      // ackTimeout (budget spent while still pending) share the reuse
      // path: SAME session, fresh token, bounded retries.
      if (canRetry && !shutdownHappened()) {
        _pairingRetries = attempt;

        final retryAfter = _lastRejectRetryAfterSeconds ?? 0;

        var waitSeconds = retryAfter.clamp(0, _maxRetryAfterSeconds);

        // Never wait past the session TTL either.
        if (expiresAt != null) {
          final remainingSeconds =
              expiresAt.difference(DateTime.now().toUtc()).inSeconds;

          if (remainingSeconds >= 0 && remainingSeconds < waitSeconds) {
            waitSeconds = remainingSeconds;
          }
        }

        if (waitSeconds > 0) {
          await Future<void>.delayed(Duration(seconds: waitSeconds));
        }

        continue;
      }

      // Retries exhausted for this session (or a shutdown raced us):
      // full cleanup deletes the orphan so the laptop stops discovering
      // a dead entry.
      await _shutdown();
      return null;
    }
  }

  Future<String?> _findLaptopDeviceId(
    String token, {
    Future<http.Response?> Function(String token, String path)? get,
  }) async {
    final accountId = await ApiService.currentAccountId(token: token);

    // Use the explicitly paired laptop device id - never the first
    // non-phone device, and never a silent switch to another laptop.
    if (accountId == null || accountId.isEmpty) {
      return null;
    }

    final selected = await PairedLaptopDeviceId.read(accountId);

    if (selected == null || selected.isEmpty) {
      // No laptop is paired for this account. Relay setup cannot
      // proceed - the user must pair first.
      return null;
    }

    // Verify the selected laptop is still registered and active for
    // this account. A revoked or missing device is a clear recoverable
    // error - never fall back to another registered laptop.
    // Transport failures (timeouts, network errors) and malformed
    // responses are all treated as "no usable laptop id" - never
    // fall back to another device.
    try {
      final res = await (get ?? _getOnline)(token, '/api/v1/devices');

      if (res == null || res.statusCode != 200) {
        return null;
      }

      final data = jsonDecode(res.body);

      if (data is! Map || data['devices'] is! List) {
        return null;
      }

      for (final device in (data['devices'] as List)) {
        if (device is Map) {
          final id = device['device_id']?.toString() ?? '';
          if (id == selected) {
            final status = device['status']?.toString() ?? '';
            return status == 'active' ? selected : null;
          }
        }
      }

      // Selected laptop missing from the account's device list.
      return null;
    } catch (_) {
      return null;
    }
  }

  /// The phone registers itself as a device of class `phone` with the
  /// online backend (E-6 Option A), and relay sessions validate both
  /// device ids, so register a stable phone identity once per ACCOUNT
  /// and remember it.
  ///
  /// The identity is account-bound (see phone_device_identity.dart):
  /// account A's id is never returned for account B, and the unscoped
  /// legacy value is never read. [post] exists so tests can run this
  /// production logic against a scripted transport; production always
  /// uses the online backend helper.
  Future<String> _ensurePhoneDeviceId(
    String token, {
    Future<http.Response?> Function(
      String token,
      String path,
      Map<String, dynamic> body,
    )? post,
  }) async {
    final accountId = await ApiService.currentAccountId(token: token);

    final existing =
        accountId == null ? null : await PhoneDeviceIdentity.read(accountId);

    if (existing != null && existing.isNotEmpty) {
      return existing;
    }

    final deviceId = 'phone-'
        '${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}'
        '${(deviceIdHashSeed() & 0xFFFF).toRadixString(36)}';

    final send = post ?? _postOnline;

    final res = await send(
      token,
      '/api/v1/devices/register',
      {
        'device_id': deviceId,
        'device_name': 'My Cloud phone',
        // E-6 Option A: the class is declared here, never inferred. The
        // backend's Basic one-laptop limit counts laptop rows only, so a
        // phone row created under Premium or a trial can no longer take
        // the account's own laptop slot when Premium ends. Migration 0016
        // typed the pre-existing `phone-` rows once; every row registered
        // from now on carries its type here. Omitting it would default the
        // row to 'laptop' server-side and recreate the old lockout.
        'device_type': 'phone',
      },
    );

    if (res != null && (res.statusCode == 200 || res.statusCode == 201)) {
      // Only a registered id is remembered: an id returned without a
      // successful registration was never a device the backend knows.
      if (accountId != null) {
        await PhoneDeviceIdentity.save(accountId, deviceId);
      }
      return deviceId;
    }

    // Registration failed — still return the id; the session create
    // will surface the real error path (device not registered → 4xx).
    return deviceId;
  }

  /// TESTING SEAM: runs the production read/generate/register/persist
  /// path for the phone device identity against a scripted transport.
  /// Production always goes through [_ensurePhoneDeviceId] above.
  @visibleForTesting
  static Future<String> ensurePhoneDeviceIdForTesting(
    String token, {
    required Future<http.Response?> Function(
      String token,
      String path,
      Map<String, dynamic> body,
    ) post,
  }) {
    return RelayService.instance._ensurePhoneDeviceId(token, post: post);
  }

  /// TESTING SEAM: runs the production laptop-device-id selection
  /// path against a scripted devices-list transport.
  /// Production always goes through [_findLaptopDeviceId] above.
  @visibleForTesting
  static Future<String?> findLaptopDeviceIdForTesting(
    String token, {
    required Future<http.Response?> Function(
      String token,
      String path,
    ) get,
  }) async {
    return RelayService.instance._findLaptopDeviceId(token, get: get);
  }

  static int deviceIdHashSeed() =>
      DateTime.now().microsecondsSinceEpoch & 0xFFFF;

  // ------------------------------------------------------------------
  // Online backend helpers (account token)
  // ------------------------------------------------------------------

  Future<http.Response?> _postOnline(
    String token,
    String path,
    Map<String, dynamic> body,
  ) async {
    return _sendOnline(() async {
      return http
          .post(
            Uri.parse('${ApiService.onlineBaseUrl}$path'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 15));
    });
  }

  Future<http.Response?> _getOnline(String token, String path) {
    return _sendOnline(() async {
      return http.get(
        Uri.parse('${ApiService.onlineBaseUrl}$path'),
        headers: {'Authorization': 'Bearer $token'},
      ).timeout(const Duration(seconds: 15));
    });
  }

  static Future<http.Response?> _sendOnline(
    Future<http.Response> Function() send,
  ) async {
    try {
      return await send();
    } catch (_) {
      return null;
    }
  }

  // ------------------------------------------------------------------
  // Relay connection (JCR1 frames, spec §9)
  // ------------------------------------------------------------------

  Future<bool> _connect(String relayToken) async {
    // The pin is a FALLBACK, not a prerequisite (F-1, revised).
    // Standard chain + hostname validation always runs first, and a
    // CA-issued certificate connects on that alone - onBadCertificate
    // is not even invoked. So the pin's only job is to admit a relay
    // deployed with a self-signed certificate, and there it remains an
    // exact, time-valid match or nothing.
    //
    // A missing pin therefore means "CA-validated only", NEVER "accept
    // anything": an untrusted certificate with no pin returns false
    // from the callback below and the handshake throws.
    //
    // This also removes a rotation trap: pinning a Let's Encrypt leaf
    // meant every automatic renewal (60-90 days) silently broke pairing
    // until RELAY_TLS_FINGERPRINT was updated and the backend restarted.
    final expectedFingerprint = _relayFingerprint;

    final socket = await SecureSocket.connect(
      _relayHost!,
      _relayPort!,
      timeout: const Duration(seconds: 15),
      onBadCertificate: (cert) =>
          relayTrustDecision(cert, expectedFingerprint),
    );

    _socket = socket;

    // NAT keep-alive (P0 #4): silent idle connections die behind
    // aggressive mobile NATs. dart:io does not expose SO_KEEPALIVE
    // (SocketOption only knows tcpNoDelay), so the phone keeps the
    // tunnel alive at the APPLICATION level instead: while a session is
    // confirmed established, _keepAliveTimer sends a tiny mux ABORT
    // envelope every _keepAliveInterval seconds — the laptop treats an
    // ABORT for an unknown stream as a pure no-op (no local bridge, no
    // response), so this is cheap traffic that refreshes NAT mappings
    // without touching JCR1 framing or the E2E layer, and it makes no
    // assumption about per-platform kernel keep-alive options.
    // MSG_AUTH {"relay_token": "..."}
    final authPayload = jsonEncode({'relay_token': relayToken});
    socket.add(_jcrFrame(0x03, utf8.encode(authPayload)));

    // The frames we send on this relay connection are all mine: the
    // socket writes are serialized by dart:io, no lock needed.
    // (A pairing re-auth reuses the loopback proxy from the previous
    // attempt — start a server only when there is none.)
    if (_proxyServer == null) {
      await _startProxy();
    }

    // Pump incoming relay frames → mux → per-stream responses.
    _pumpIncoming(socket);

    return true;
  }

  /// 12-byte JCR1 header: magic 'JCR1', version 1, type, reserved(2),
  /// payload length (u32 big-endian).
  static Uint8List _jcrFrame(int msgType, List<int> payload) {
    final out = BytesBuilder();
    out.add('JCR1'.codeUnits);
    out.addByte(0x01); // version
    out.addByte(msgType);
    out.addByte(0x00);
    out.addByte(0x00);
    final len = ByteData(4)..setUint32(0, payload.length, Endian.big);
    out.add(len.buffer.asUint8List());
    out.add(payload);
    return out.toBytes();
  }

  // ------------------------------------------------------------------
  // Local proxy HTTP server → relay streams
  // ------------------------------------------------------------------

  Future<void> _startProxy() async {
    var streamId = 0;

    _proxyServer = await HttpServer.bind('127.0.0.1', 0);

    _proxyServer!.listen((HttpRequest request) async {
      final myStreamId = streamId++;

      try {
        await _bridgeRequest(request, myStreamId);
      } catch (_) {
        try {
          request.response.statusCode = HttpStatus.badGateway;
          await request.response.close();
        } catch (_) {}
      }
    });
  }

  Future<void> _bridgeRequest(HttpRequest request, int streamId) async {
    final socket = _socket;
    if (socket == null) {
      throw StateError('Relay tunnel is not connected.');
    }

    // Build the forwarded HTTP/1.1 request.
    final buffer = BytesBuilder();

    final pathWithQuery = request.uri.toString();
    buffer.add(utf8
        .encode('${request.method} /$pathWithQuery'.replaceFirst('//', '/')));
    buffer.add(utf8.encode(' HTTP/1.1\r\n'));

    // ForceConnection close: the laptop server answers per request and
    // half-closes the stream when its local socket EOFs, which is how
    // we know the response is complete.
    var sentConnectionClose = false;

    request.headers.forEach((name, values) {
      if (name.toLowerCase() == 'connection') {
        buffer.add(utf8.encode('Connection: close\r\n'));
        sentConnectionClose = true;
        return;
      }
      // hop-by-hop and framing headers we replace ourselves
      if (name.toLowerCase() == 'host') {
        buffer.add(utf8.encode('Host: jcloud-laptop\r\n'));
        return;
      }
      if (name.toLowerCase() == 'content-length') {
        return; // recomputed from the actual body below
      }
      for (final value in values) {
        buffer.add(utf8.encode('$name: $value\r\n'));
      }
    });

    if (!sentConnectionClose) {
      buffer.add(utf8.encode('Connection: close\r\n'));
    }

    // Send the head first, then stream the body as it arrives. Buffering
    // the whole body (the old _readBody) needed roughly twice the file
    // size in RAM and only started the upload after the last byte was
    // read, which made a 50 MB upload an OOM risk and an apparent 0%
    // stall.
    final declaredLength = request.contentLength;

    if (declaredLength < 0) {
      // No Content-Length (chunked request): fall back to buffering so
      // the forwarded request still carries a length.
      final body = await _readBody(request);
      buffer.add(utf8.encode('Content-Length: ${body.length}\r\n\r\n'));
      buffer.add(body);
      _sendPlain(socket, streamId, buffer.takeBytes());
    } else {
      buffer.add(utf8.encode('Content-Length: $declaredLength\r\n\r\n'));

      // The head goes out first, on its own: the laptop tags the stream
      // with X-JCloud-Relay by splitting the first DATA envelope at the
      // request line, so the head must not wait behind body bytes.
      _sendPlain(socket, streamId, buffer.takeBytes());

      await for (final chunk in request) {
        _sendPlain(socket, streamId, chunk);
        // Backpressure: without this the whole file would queue in the
        // socket's user-space buffer instead of pacing the reader.
        await socket.flush();
      }
    }

    _muxSend(socket, streamId, _muxHalfClose, null);

    // Read the response from the relay and pipe it to the caller.
    // Resolved by the incoming-frame pump.
    final completer = _pendingStreams[streamId] = _StreamCompleter();

    try {
      final head = await completer.head.future.timeout(
        const Duration(seconds: 30),
      );

      request.response.statusCode = head.status;
      head.headers.forEach((name, values) {
        if (_isHoppedResponseHeader(name)) return;
        for (final value in values) {
          try {
            request.response.headers.add(name, value);
          } catch (_) {}
        }
      });

      // The laptop's Content-Length is an end-to-end framing attribute of
      // ITS response, not a hop-by-hop instruction for the relay. Re-emitting
      // it lets the caller see the size (progress bar, byte counters) and
      // discover a truncated body instead of trusting a chunked EOF.
      final headContentLength = contentLengthFromResponseHead(head.headers);
      if (headContentLength != null) {
        request.response.contentLength = headContentLength;
      }

      await for (final chunk in completer.bodyStream()) {
        request.response.add(chunk);
        await request.response.flush();
      }

      await request.response.close();
    } finally {
      _pendingStreams.remove(streamId);
    }
  }

  /// Reads the (possibly chunked) raw HTTP response header + body from
  /// the decoded relay stream and re-emits it in a parseable way — we
  /// parse the status line and headers once, then stream the body.
  static const _hopHeaders = {
    'connection',
    'transfer-encoding',
    'keep-alive',
    'content-length',
  };

  /// Whether a header of the laptop's response must be dropped when it
  /// is re-emitted on the phone's loopback hop.
  ///
  /// Hop-by-hop only. `Content-Length` is in this set because dart:io
  /// forbids adding that header by hand; the value still has to reach
  /// the caller (progress bar, byte counters, truncation check), so it
  /// is carried by [contentLengthFromResponseHead] +
  /// `response.contentLength` instead. Everything else the laptop sent
  /// is re-emitted unchanged.
  static bool _isHoppedResponseHeader(String name) =>
      _hopHeaders.contains(name.toLowerCase());

  /// The laptop's `Content-Length` for a parsed response head, or null
  /// when it is absent, unparseable or ambiguous.
  static int? contentLengthFromResponseHead(Map<String, List<String>> head) {
    for (final entry in head.entries) {
      if (entry.key.toLowerCase() != 'content-length') continue;
      if (entry.value.length != 1) return null;
      final parsed = int.tryParse(entry.value.first.trim());
      if (parsed == null || parsed < 0) return null;
      return parsed;
    }
    return null;
  }

  @visibleForTesting
  static bool isHoppedResponseHeaderForTesting(String name) =>
      _isHoppedResponseHeader(name);

  @visibleForTesting
  static int? contentLengthFromResponseHeadForTesting(
          Map<String, List<String>> head) =>
      contentLengthFromResponseHead(head);

  /// Chunk plaintext into mux DATA envelopes and send it.
  ///
  /// Every envelope must fit the u16 mux length field and the
  /// MSG_TRANSPORT frame limit, so the plaintext is split before
  /// encryption exactly like relay_client.py does.
  void _sendPlain(Socket socket, int streamId, List<int> plain) {
    var offset = 0;

    while (offset < plain.length) {
      final end = (offset + _maxDataPlaintext).clamp(0, plain.length);

      _muxSend(
        socket,
        streamId,
        _muxData,
        _e2eCipher!.encrypt(
          Uint8List.fromList(plain.sublist(offset, end)),
        ),
      );

      offset = end;
    }
  }

  static Future<Uint8List> _readBody(HttpRequest request) async {
    final builder = BytesBuilder();
    await for (final chunk in request) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  // ------------------------------------------------------------------
  // Incoming frames → pending streams
  // ------------------------------------------------------------------

  final Map<int, _StreamCompleter> _pendingStreams = {};

  /// A view of the unconsumed frame bytes. `BytesBuilder.toBytes()` copies;
  /// the buffer is reset whenever a socket callback finishes with it, so
  /// the copy sits at one per socket chunk, not one per frame.
  Uint8List _framePendingBytes() {
    if (_framePendingOffset == 0) return _framePending.toBytes();
    final full = _framePending.toBytes();
    final remaining = full.length - _framePendingOffset;
    final view = Uint8List.view(
      full.buffer,
      full.offsetInBytes + _framePendingOffset,
      remaining,
    );
    // Compact so the next callback starts at offset 0 again.
    _framePending.clear();
    _framePendingOffset = 0;
    _framePending.add(view);
    return view;
  }

  // ------------------------------------------------------------------
  // Test seams (RELAY_TRANSFER_UI_LATENCY_FIX / findings B + C). Pure
  // drive points for the intake path: they let a test feed JCR1 frames
  // with no relay socket and read back what the caller would have
  // received, which is exactly what the copy/straddle regressions
  // would break.
  // ------------------------------------------------------------------

  /// Feeds raw bytes as if they had arrived on the relay socket.
  ///
  /// Chunking is the test's business: passing odd-sized pieces here is
  /// how the straddling buffers are exercised.
  @visibleForTesting
  void receiveForTest(List<int> bytes) {
    _framePending.add(Uint8List.fromList(bytes));
    _drainFrames();
  }

  /// Registers a response collector for [streamId] and installs the E2E
  /// key so the test can seal envelopes the way the laptop does.
  @visibleForTesting
  void installStreamForTest(int streamId, {required Uint8List e2eKey}) {
    _e2eCipher = RelayE2eCipher.forKey(e2eKey);
    _pendingStreams[streamId] = _StreamCompleter();
  }

  @visibleForTesting
  Map<String, List<String>>? headForTest(int streamId) =>
      _pendingStreams[streamId]?._parsedHead?.headers;

  /// Whether [streamId]'s head parser has seen the blank line yet. The
  /// collected bytes can still be advancing while this stays false —
  /// that is exactly the state finding C is about.
  @visibleForTesting
  bool headersParsedForTest(int streamId) =>
      _pendingStreams[streamId]?.headersParsed ?? false;

  /// Resolves when [streamId]'s head future settles: true when a head was
  /// parsed, false when the stream failed first (closed before the head
  /// arrived). A transfer whose response never produces a head must
  /// settle this way rather than leave the caller waiting.
  @visibleForTesting
  Future<bool> headSettledForTest(int streamId) async {
    final stream = _pendingStreams[streamId];
    if (stream == null) return false;
    try {
      await stream.head.future;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Closes a test-installed collector, the way a FIN or a torn-down
  /// transfer does.
  @visibleForTesting
  void closeStreamForTest(int streamId) {
    _pendingStreams.remove(streamId)?.close();
  }

  @visibleForTesting
  Stream<Uint8List>? bodyForTest(int streamId) =>
      _pendingStreams[streamId]?.bodyStream();

  void _pumpIncoming(Socket socket) {
    socket.listen(
      (chunk) {
        _framePending.add(chunk);
        _drainFrames();
      },
      onError: (_) => _teardownSocket(socket),
      onDone: () => _teardownSocket(socket),
    );
  }

  /// Bytes received so far but not yet consumed as full JCR1 frames.
  /// Frames can straddle socket chunks, so accumulation survives
  /// across listen() callbacks.
  /// Bytes received so far but not yet consumed as full JCR1 frames.
  /// Frames can straddle socket chunks, so accumulation survives
  /// across listen() callbacks.
  ///
  /// Held as one buffer plus a consumed offset instead of the old
  /// `List<int>` + `removeRange(0, total)`: shifting the whole
  /// remainder per frame is O(remaining) and, over a relay transfer,
  /// O(n²) in the bytes in flight. Only the actual frame payload is
  /// copied, and only when the socket chunks demand it.
  final BytesBuilder _framePending = BytesBuilder();
  var _framePendingOffset = 0;

  void _drainFrames() {
    while (true) {
      final pending = _framePending.length - _framePendingOffset;

      if (pending < 12) {
        if (pending == 0 && _framePendingOffset > 0) {
          _framePending.clear();
          _framePendingOffset = 0;
        }
        return; // wait for more bytes
      }

      final bytes = _framePendingBytes();
      final head = _framePendingOffset;

      // 'JCR1'
      if (bytes[head] != 0x4A ||
          bytes[head + 1] != 0x43 ||
          bytes[head + 2] != 0x52 ||
          bytes[head + 3] != 0x31) {
        // Garbled stream — kill the tunnel.
        _shutdown();
        return;
      }

      final msgType = bytes[head + 5];
      final payloadLen = (bytes[head + 8] << 24) |
          (bytes[head + 9] << 16) |
          (bytes[head + 10] << 8) |
          bytes[head + 11];
      final total = 12 + payloadLen;

      if (pending < total) return; // wait for more bytes

      final payload = Uint8List.view(
        bytes.buffer,
        bytes.offsetInBytes + head + 12,
        payloadLen,
      );
      _framePendingOffset += total;

      if (msgType == _msgTransport) {
        _drainMux(payload);
      } else if (msgType == 0x04 /* CLOSE */) {
        // Relay ended the session (shutdown / expiry / revocation).
        _shutdown();
        return;
      } else if (msgType == 0x05 /* REJECT */) {
        // The relay refused THIS pairing attempt. The payload says why:
        // pairing_timeout / pairing_failed mean the session is still
        // perfectly valid (keep it for a re-auth); anything else
        // (auth_failed / unauthorized / session_limit…) is terminal for
        // the session and goes through the full teardown (backend
        // DELETE included).
        _recordReject(payload);

        if (_isReusableRejectReason(_lastRejectReason)) {
          _teardownSocket();
        } else {
          _shutdown();
        }

        return;
      }
    }
  }

  /// Parses a MSG_REJECT payload:
  /// `{"reason": "...", "retry_after_seconds": n}`.
  void _recordReject(Uint8List payload) {
    try {
      final data = jsonDecode(utf8.decode(payload));

      if (data is Map) {
        _lastRejectReason = data['reason']?.toString();

        final retry = data['retry_after_seconds'];

        if (retry is num && retry >= 0) {
          _lastRejectRetryAfterSeconds = retry.toInt();
        }
      }
    } catch (_) {
      // Unparseable reject: conservatively NOT reusable.
      _lastRejectReason ??= 'unknown';
      _lastRejectRetryAfterSeconds ??= 0;
    }
  }

  /// True when the phone should keep the same session after this
  /// rejection and pair again (session-reuse policy).
  static bool _isReusableRejectReason(String? reason) =>
      reason == 'pairing_timeout' || reason == 'pairing_failed';

  // ------------------------------------------------------------------
  // Test seams (P0 #2/#3). These are pure, read-only views of the
  // constants the pairing loop uses. They exist so the reuse / retry
  // policy can be verified without standing up a relay socket; the
  // production paths below keep using the private members directly.
  // ------------------------------------------------------------------

  /// Reusable-vs-permanent judgement for a parsed MSG_REJECT reason.
  /// Only `pairing_timeout` and `pairing_failed` keep the session alive;
  /// authorization refusals (Premium, revoked device, session limit,
  /// account lock) are permanent and must never be retried.
  @visibleForTesting
  static bool isReusableRejectReason(String? reason) =>
      _isReusableRejectReason(reason);

  /// Total pairing attempts allowed on ONE session: the first attempt
  /// plus at most three same-session re-auths.
  @visibleForTesting
  static int get maxPairingAttempts => _maxPairingAttempts;

  /// How long one pairing-acknowledgement round waits for the laptop.
  @visibleForTesting
  static Duration get pairingAckBudget => _pairingAckBudget;

  /// Upper bound applied to the relay's `retry_after_seconds`, so a
  /// hostile or buggy value can never stall the pairing loop.
  @visibleForTesting
  static int get maxRetryAfterSeconds => _maxRetryAfterSeconds;

  /// Envelope bytes not yet consumed as complete mux envelopes
  /// (envelopes from the laptop can straddle frame boundaries).
  /// Envelope bytes not yet consumed as complete mux envelopes
  /// (envelopes from the laptop can straddle frame boundaries).
  ///
  /// Same consumed-offset layout as [_framePending]: the old
  /// `List<int>` + `removeRange` shifted the remaining envelopes on
  /// EVERY frame, which is the O(n²) tail a busy relay transfer
  /// produced. Envelopes are now handed to the cipher as a view.
  final BytesBuilder _muxPending = BytesBuilder();
  var _muxPendingOffset = 0;

  void _drainMux(Uint8List payload) {
    if (payload.isEmpty) return;

    _muxPending.add(payload);

    var bytes = _muxPendingBytes();

    while (bytes.length - _muxPendingOffset >= 7) {
      final type = bytes[_muxPendingOffset];
      final lenLo = bytes[_muxPendingOffset + 5];
      final lenHi = bytes[_muxPendingOffset + 6];
      final envLen = (lenLo << 8) | lenHi;

      if (bytes.length - _muxPendingOffset < 7 + envLen) break;

      final streamId = (bytes[_muxPendingOffset + 1] << 24) |
          (bytes[_muxPendingOffset + 2] << 16) |
          (bytes[_muxPendingOffset + 3] << 8) |
          bytes[_muxPendingOffset + 4];

      final data = Uint8List.view(
        bytes.buffer,
        bytes.offsetInBytes + _muxPendingOffset + 7,
        envLen,
      );
      _muxPendingOffset += 7 + envLen;

      final pending = _pendingStreams[streamId];
      if (pending == null) {
        _relayTrace(
            '[RELAY] Received mux envelope for unknown stream $streamId (type=$type, len=$envLen)');
        continue;
      }

      if (type == _muxData) {
        _relayTrace(
            '[RELAY] Received DATA for stream $streamId (encrypted len=${data.length})');
        // Unwrap the laptop's E2E payload (relay fix #1). Anything
        // that fails the integrity check kills the tunnel: the frames
        // we have seen can no longer be trusted.
        final Uint8List plaintext;

        try {
          plaintext = _e2eCipher!.decrypt(data);
        } catch (e) {
          _relayTrace(
              '[RELAY] E2E decrypt FAILED for stream $streamId: $e');
          _shutdown();
          return;
        }

        pending.feed(plaintext);
      } else if (type == _muxHalfClose) {
        _relayTrace('[RELAY] Received HALF_CLOSE for stream $streamId');
        pending.close();
      } else if (type == _muxAbort) {
        _relayTrace('[RELAY] Received ABORT for stream $streamId');
        pending.fail('stream aborted');
      }
    }

    if (bytes.length - _muxPendingOffset == 0) {
      _muxPending.clear();
      _muxPendingOffset = 0;
    }
  }

  /// Same one-copy-per-socket-chunk view as [_framePendingBytes]: hands
  /// out the unconsumed envelopes and compacts the offset back to 0.
  Uint8List _muxPendingBytes() {
    if (_muxPendingOffset == 0) return _muxPending.toBytes();
    final full = _muxPending.toBytes();
    final remaining = full.length - _muxPendingOffset;
    final view = Uint8List.view(
      full.buffer,
      full.offsetInBytes + _muxPendingOffset,
      remaining,
    );
    _muxPending.clear();
    _muxPendingOffset = 0;
    _muxPending.add(view);
    return view;
  }

  void _muxSend(Socket socket, int streamId, int type, List<int>? data) {
    final env = BytesBuilder();

    env.addByte(type);
    final id = ByteData(4)..setUint32(0, streamId, Endian.big);
    env.add(id.buffer.asUint8List());
    final len = ByteData(2)..setUint16(0, data?.length ?? 0, Endian.big);
    env.add(len.buffer.asUint8List());

    if (data != null && data.isNotEmpty) {
      env.add(data);
    }

    final envelope = env.takeBytes();

    if (envelope.length > _maxTransportPayload) {
      // Unreachable: DATA plaintext is chunked by the caller and
      // HALF_CLOSE/ABORT carry no payload. Throwing instead of
      // splitting keeps one envelope per frame (the invariant the
      // laptop parses trivially) and a wrap bug can never silently
      // corrupt a stream again.
      throw StateError('mux envelope too large: ${envelope.length}');
    }

    socket.add(_jcrFrame(_msgTransport, envelope));
  }

  // ------------------------------------------------------------------
  // Pairing acknowledgement (P0 #3)
  // ------------------------------------------------------------------

  /// Compliance value only: a session we know about can never be
  /// "established-unknown-to-the-backend".
  static const String _statusEndpointUnavailable = '_statusEndpointUnavailable';

  /// Polls the authoritative session status until the pairing is
  /// confirmed — or the attempt budget (or the session TTL) is spent.
  ///
  /// Why: the phone used to hand API callers a "usable" remote base URL
  /// the moment the session was created, even though the laptop only
  /// joins 30 seconds later. This waits for the REAL pairing instead.
  /// Never throws: transient poll errors just fall through to the next
  /// poll until the budget is gone.
  Future<_PairingAckOutcome> _awaitPairingAck({
    required DateTime? expiresAt,
  }) async {
    final attemptDeadline = DateTime.now().toUtc().add(_pairingAckBudget);

    var interval = _ackPollInterval;

    // Old-backend compatibility: when the session-status endpoint 404s
    // (deployed backend predates the additive endpoint), pair
    // confirmation comes from probing the tunnel itself — ANY response
    // through the loopback proxy proves the laptop bridged a request.
    var useTunnelProbe = false;

    while (true) {
      // A REJECT may have arrived while we were sleeping/polling; its
      // handler already tore the socket down.
      final rejectedReason = _lastRejectReason;

      if (rejectedReason != null) {
        return _isReusableRejectReason(rejectedReason)
            ? _PairingAckOutcome.rejectedReusable
            : _PairingAckOutcome.rejectedPermanent;
      }

      if (_socket == null) {
        // Transport vanished without a reject: same reuse path as a
        // refused pairing.
        return _PairingAckOutcome.transportLost;
      }

      var deadline = attemptDeadline;

      if (expiresAt != null) {
        final ttl = expiresAt.subtract(const Duration(seconds: 5));

        if (ttl.isBefore(deadline)) {
          deadline = ttl;
        }
      }

      if (!DateTime.now().toUtc().isBefore(deadline)) {
        return _PairingAckOutcome.ackTimeout;
      }

      if (useTunnelProbe) {
        if (await _probeTunnel()) {
          return _PairingAckOutcome.established;
        }
      } else {
        final status = await _fetchSessionStatus();

        // Race guard: a REJECT may have landed during the HTTP call.
        final concurrent = _lastRejectReason;

        if (concurrent != null) {
          return _isReusableRejectReason(concurrent)
              ? _PairingAckOutcome.rejectedReusable
              : _PairingAckOutcome.rejectedPermanent;
        }

        final value = status?['status'] as String?;

        if (value == 'established') {
          return _PairingAckOutcome.established;
        }

        if (value == 'expired' || value == 'revoked') {
          return _PairingAckOutcome.sessionDead;
        }

        if (value == _statusEndpointUnavailable) {
          useTunnelProbe = true;
          continue;
        }

        // 'pending' / unknown → keep polling until the budget ends.
      }

      await Future<void>.delayed(interval);

      interval = interval * 1.25;

      if (interval > _ackPollIntervalMax) {
        interval = _ackPollIntervalMax;
      }
    }
  }

  /// Reads the authoritative session status from the additive,
  /// owner-only endpoint. Returns null on TRANSIENT problems (network
  /// hiccup, non-404 HTTP failures) so the caller keeps polling.
  Future<Map<String, dynamic>?> _fetchSessionStatus() async {
    final sessionId = _relaySessionId;

    if (sessionId == null) {
      return null;
    }

    final token = await OnlineService.getToken();

    if (token == null || token.isEmpty) {
      return null;
    }

    final res = await _getOnline(
      token,
      '/api/v1/relay/sessions/$sessionId',
    );

    if (res == null) {
      return null;
    }

    if (res.statusCode == 404) {
      // We KNOW the session exists (we created it in this block), so a
      // 404 means the deployed backend predates the status endpoint.
      return {'status': _statusEndpointUnavailable};
    }

    if (res.statusCode != 200) {
      return null;
    }

    try {
      final data = jsonDecode(res.body);

      if (data is Map<String, dynamic>) {
        return data;
      }
    } catch (_) {}

    return null;
  }

  /// Tunnel probe for deployments whose online backend predates the
  /// status endpoint: one real request THROUGH the relay tunnel. Any
  /// HTTP response — even an error status — proves phone → relay →
  /// laptop → relay → phone works end to end, i.e. the pairing is real.
  /// Uses `/api/v1/health`, which the laptop server serves.
  Future<bool> _probeTunnel() async {
    final server = _proxyServer;

    if (server == null || _socket == null) {
      return false;
    }

    final client = http.Client();

    try {
      await client
          .get(Uri.parse('http://127.0.0.1:${server.port}/api/v1/health'))
          .timeout(const Duration(seconds: 10));

      return true;
    } catch (_) {
      return false;
    } finally {
      try {
        client.close();
      } catch (_) {}
    }
  }

  // ------------------------------------------------------------------
  // Session/token plumbing for the reuse flow
  // ------------------------------------------------------------------

  /// Mints a fresh (`relay_token`, e2e key) pair for the CURRENT
  /// session. Tokens are single-use and authorization is fully
  /// backend-authoritative, so any non-200 here is permanent — the
  /// caller must not blind-retry Premium/revocation failures.
  Future<_RelayMint?> _mintPhoneToken(
    String accountToken,
    String phoneDeviceId,
  ) async {
    final sessionId = _relaySessionId;

    if (sessionId == null) {
      return null;
    }

    final tokenRes = await _postOnline(
      accountToken,
      '/api/v1/relay/sessions/$sessionId/token',
      {'role': 'phone', 'device_id': phoneDeviceId},
    );

    if (tokenRes == null || tokenRes.statusCode != 200) {
      return null;
    }

    final tokenData = jsonDecode(tokenRes.body) as Map<String, dynamic>;

    final relayToken = tokenData['relay_token'] as String?;

    if (relayToken == null || relayToken.isEmpty) {
      return null;
    }

    // The session key is DERIVED from the session id, so a re-auth mint
    // for the same session returns the same value.
    final e2eKey = RelayE2e.decodeKey(tokenData['session_key']?.toString());

    if (e2eKey == null) {
      return null;
    }

    return _RelayMint(relayToken, e2eKey);
  }

  // ------------------------------------------------------------------
  // Teardown
  // ------------------------------------------------------------------

  /// Starts the established-phase heartbeat. Callers invoke this ONLY
  /// after the pairing ack confirmed the session.
  void _startKeepAlive() {
    _stopKeepAlive();

    _keepAliveTimer = Timer.periodic(_keepAliveInterval, (_) {
      final socket = _socket;

      if (socket == null) {
        _stopKeepAlive();
        return;
      }

      try {
        // Empty ABORT: the laptop pops an unknown stream id. Two cases
        // and both harmless: paired → pure no-op bookkeeping; mid-pair-
        // ing → dropped like every other transport frame. The point is
        // the bytes MOVING through the tunnel, not what they mean.
        _muxSend(socket, _keepAliveStreamId, _muxAbort, null);
      } catch (_) {
        // Any transport error is delivered by the socket listener.
      }
    });
  }

  void _stopKeepAlive() {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
  }

  /// Backends stamp timestamps as naive ISO-8601 UTC ("2026-01-02T03:
  /// 04:05"). Dart would parse a zone-less stamp as DEVICE-LOCAL time,
  /// skewing every TTL/freshness comparison on non-UTC devices. This
  /// helper normalizes the stamp to real UTC.
  static DateTime? parseBackendUtc(String? iso) {
    if (iso == null || iso.isEmpty) {
      return null;
    }

    var value = iso.trim();

    if (value.isEmpty) {
      return null;
    }

    final hasZone = value.endsWith('Z') ||
        (value.length >= 6 &&
            (value[value.length - 6] == '+' || value[value.length - 6] == '-'));

    if (!hasZone) {
      value = '${value}Z';
    }

    return DateTime.tryParse(value)?.toUtc();
  }

  /// Socket-only teardown for a RECOVERABLE pairing attempt (reuse
  /// policy): the relay closed the connection while or after refusing
  /// the pairing, but the SESSION stays valid server-side — session id,
  /// relay address, TLS pin and the local proxy server all survive so
  /// [._ensureLocked] can re-auth the SAME session. In-flight proxied
  /// requests still get an immediate failure.
  ///
  /// Once the session was CONFIRMED established, a lost transport is
  /// instead terminal (see [_sessionEstablished]) — this method
  /// delegates to the full [_shutdown] in that case.
  Future<void> _teardownSocket([Socket? socket]) async {
    final target = socket ?? _socket;

    if (target != null && identical(_socket, target)) {
      _socket = null;
    }

    for (final pending in _pendingStreams.values) {
      pending.fail('relay tunnel closed');
    }
    _pendingStreams.clear();

    _framePending.clear();
    _muxPending.clear();

    if (_sessionEstablished) {
      await _shutdown();
      return;
    }

    try {
      target?.destroy();
    } catch (_) {}
  }

  Future<void> _shutdown() async {
    _generation++;

    final socket = _socket;
    _socket = null;

    final server = _proxyServer;
    _proxyServer = null;

    _e2eCipher = null;
    _relayHost = null;
    _relayPort = null;
    _relayFingerprint = null;
    _sessionEstablished = false;
    _pairingRetries = 0;
    _lastRejectReason = null;
    _lastRejectRetryAfterSeconds = null;
    _sessionExpiresAt = null;

    _framePending.clear();
    _muxPending.clear();

    for (final pending in _pendingStreams.values) {
      pending.fail('relay tunnel closed');
    }
    _pendingStreams.clear();

    try {
      socket?.destroy();
    } catch (_) {}

    try {
      await server?.close(force: true);
    } catch (_) {}

    // The session we created is now orphaned (we never paired). Tell
    // the backend so the laptop doesn't keep polling a dead entry.
    final sessionId = _relaySessionId;
    final token = await OnlineService.getToken();
    _relaySessionId = null;

    if (sessionId != null && token != null && token.isNotEmpty) {
      try {
        await http.delete(
          Uri.parse('${ApiService.onlineBaseUrl}'
              '/api/v1/relay/sessions/$sessionId'),
          headers: {'Authorization': 'Bearer $token'},
        ).timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
  }
}

/// Outcome of one pairing-acknowledgment attempt (status polling or
/// tunnel probe).
enum _PairingAckOutcome {
  /// The backend reports the session as established (or the tunnel
  /// proved itself end to end): pairing is real.
  established,

  /// The relay refused the pairing with a KEEP-SESSION reason
  /// (pairing_timeout / pairing_failed): re-auth the same session.
  rejectedReusable,

  /// Permanent refusal (auth_failed / unauthorized / session_limit) or
  /// the backend says expired/revoked: the session is spent.
  rejectedPermanent,

  /// Device/binding no longer valid: expired or revoked session.
  sessionDead,

  /// Budget elapsed while the backend still said 'pending': treat
  /// exactly like a pairing timeout (same reuse path).
  ackTimeout,

  /// The relay connection vanished (EOF/socket error) without a
  /// parsed reject: same reuse path when still unpaired.
  transportLost,
}

/// Collects the laptop's HTTP response for one proxied request: the
/// first DATA envelope carries the status line + headers, everything
/// after the first blank line is body streamed until HALF_CLOSE.
class _StreamCompleter {
  final _head = Completer<_ResponseHead>();
  final _body = StreamController<Uint8List>();
  var _headDone = false;
  var _buffer = BytesBuilder();

  /// Bytes of the head already searched for the blank line. A 4-byte
  /// delimiter can straddle a socket chunk, so the overlap is kept.
  static const int _headScanOverlap = 3;
  var _scanned = 0;

  _ResponseHead? _parsedHead;

  Completer<_ResponseHead> get head => _head;

  Stream<Uint8List> bodyStream() => _body.stream;

  _ResponseHead? get parsedHead => _parsedHead;

  bool get headersParsed => _headDone;

  void feed(Uint8List chunk) {
    if (_headDone) {
      _body.add(chunk);
      return;
    }

    _buffer.add(chunk);
    final raw = _buffer.takeBytes();
    _buffer = BytesBuilder();

    final split = _findHeaderEnd(raw, _scanned);

    if (split == null) {
      // Keep the tail that can still start a delimiter: the next
      // search resumes there instead of rescanning the whole head.
      if (raw.length > _headScanOverlap) {
        _scanned = raw.length - _headScanOverlap;
        _buffer.add(Uint8List.sublistView(raw, _scanned));
      } else {
        _scanned = 0;
        _buffer.add(raw);
      }
      return;
    }

    _scanned = split;

    final headBytes = raw.sublist(0, split);
    final rest = Uint8List.sublistView(raw, split);

    final text = utf8.decode(headBytes, allowMalformed: true);
    final lines = text.split('\r\n');

    var status = 502;
    if (lines.isNotEmpty) {
      final parts = lines.first.split(' ');
      if (parts.length >= 2) {
        status = int.tryParse(parts[1]) ?? 502;
      }
    }

    final headers = <String, List<String>>{};
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon > 0) {
        final name = line.substring(0, colon).trim();
        final value = line.substring(colon + 1).trim();
        headers.putIfAbsent(name, () => []).add(value);
      }
    }

    _parsedHead = _ResponseHead(status, headers);
    _headDone = true;
    _relayTrace(
        '[RELAY] _StreamCompleter parsed HEAD: status=$status');
    _relayTracemap('[RELAY] _StreamCompleter parsed HEAD: headers', headers);

    if (rest.isNotEmpty) {
      _body.add(rest);
    }

    _head.complete(_parsedHead!);
  }

  void close() {
    if (!_head.isCompleted) {
      _head.completeError(StateError('response closed before headers'));
    }
    _body.close();
  }

  void fail(String message) {
    if (!_head.isCompleted) {
      _head.completeError(StateError(message));
    }
    _body.addError(StateError(message));
    _body.close();
  }

  static int? _findHeaderEnd(Uint8List raw, int from) {
    for (var i = from; i + 3 < raw.length; i++) {
      if (raw[i] == 13 &&
          raw[i + 1] == 10 &&
          raw[i + 2] == 13 &&
          raw[i + 3] == 10) {
        return i + 4;
      }
    }
    return null;
  }
}

void _relayTracemap(String prefix, Map<String, List<String>> map) {
  if (kDebugMode && _relayTraceEnabled) {
    debugPrint('$prefix=$map');
  }
}

class _ResponseHead {
  final int status;
  final Map<String, List<String>> headers;

  _ResponseHead(this.status, this.headers);
}

/// One successful token mint for the CURRENT relay session: a fresh
/// single-use relay token plus the (derived, stable) E2E traffic key.
class _RelayMint {
  final String relayToken;
  final Uint8List e2eKey;

  _RelayMint(this.relayToken, this.e2eKey);
}
