import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'api_service.dart';
import 'online_service.dart';
import 'relay_e2e.dart';
import 'relay_tls_trust.dart';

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
  /// together with the relay address it belongs to. Null → the relay
  /// connection is refused (fail closed); there is no accept-any
  /// fallback.
  String? _relayFingerprint;

  /// Per-session E2E traffic key (relay security fix #1). Received in
  /// the token-mint response from the online backend; every mux DATA
  /// payload between the phone and the laptop is AES-256-GCM under it
  /// so the relay only ever sees ciphertext. Null → tunnel does not
  /// start (fail closed).
  Uint8List? _e2eKey;

  bool get isActive => _socket != null && _proxyServer != null;

  /// Returns a base URL that routes through the relay tunnel, or null
  /// when relay access is not possible (offline, no laptop, backend
  /// refused, Premium required…).
  static Future<String?> ensureRelayBaseUrl() async {
    try {
      return await instance._ensure();
    } catch (e) {
      return null;
    }
  }

  /// Tears the tunnel down (app going offline / switching networks).
  static Future<void> shutdown() => instance._shutdown();

  // ------------------------------------------------------------------
  // Setup
  // ------------------------------------------------------------------

  Future<String?> _ensure() async {
    if (isActive) {
      return 'http://127.0.0.1:${_proxyServer!.port}';
    }

    final token = await OnlineService.getToken();

    if (token == null || token.isEmpty) {
      return null;
    }

    final laptopDeviceId = await _findLaptopDeviceId(token);

    if (laptopDeviceId == null) {
      return null;
    }

    final phoneDeviceId = await _ensurePhoneDeviceId(token);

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

    if (relayHost.isEmpty || relayPort is! num) {
      // Backend has no relay address configured.
      return null;
    }

    _relayHost = relayHost;
    _relayPort = relayPort.toInt();
    _relaySessionId = session['relay_session_id'].toString();

    // F-1: the TLS pin must arrive in the same authenticated response
    // that told us where the relay is. Without it we do not connect —
    // silently trusting any certificate is no longer an option.
    final relayFingerprint = RelayTlsTrust.normalizeFingerprint(
      session['relay_tls_fingerprint']?.toString(),
    );

    if (relayFingerprint == null) {
      await _shutdown();
      return null;
    }

    _relayFingerprint = relayFingerprint;

    // 2. Mint the single-use phone token.
    final tokenRes = await _postOnline(
      token,
      '/api/v1/relay/sessions/$_relaySessionId/token',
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

    // E2E tunnel key (same derivation as the laptop side). A missing
    // or malformed key means we would ship plaintext again, so treat
    // that exactly like a refused token.
    final e2eKey = RelayE2e.decodeKey(tokenData['session_key']?.toString());

    if (e2eKey == null) {
      return null;
    }

    _e2eKey = e2eKey;

    // 3. Connect + authenticate at the relay, 4. start the bridge.
    final ok = await _connect(relayToken);
    if (!ok) {
      return null;
    }

    return 'http://127.0.0.1:${_proxyServer!.port}';
  }

  Future<String?> _findLaptopDeviceId(String token) async {
    final res = await _getOnline(token, '/api/v1/devices');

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
        if (id.isNotEmpty) {
          // The laptop is any registered device of this account that
          // is not us (we register as phone-<id>).
          if (!id.startsWith('phone-')) {
            return id;
          }
        }
      }
    }

    return null;
  }

  /// The phone is not a "device" in the online backend yet — relay
  /// sessions validate both device ids, so register a stable phone
  /// identity once and remember it.
  Future<String> _ensurePhoneDeviceId(String token) async {
    final prefs = await SharedPreferences.getInstance();

    var deviceId = prefs.getString('phone_device_id');

    if (deviceId != null && deviceId.isNotEmpty) {
      return deviceId;
    }

    deviceId = 'phone-'
        '${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}'
        '${(deviceIdHashSeed() & 0xFFFF).toRadixString(36)}';

    final res = await _postOnline(
      token,
      '/api/v1/devices/register',
      {
        'device_id': deviceId,
        'device_name': 'My Cloud phone',
      },
    );

    if (res != null && (res.statusCode == 200 || res.statusCode == 201)) {
      await prefs.setString('phone_device_id', deviceId);
      return deviceId;
    }

    // Registration failed — still return the id; the session create
    // will surface the real error path (device not registered → 4xx).
    return deviceId;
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
      return http.post(
        Uri.parse('${ApiService.onlineBaseUrl}$path'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $token',
        },
        body: jsonEncode(body),
      ).timeout(const Duration(seconds: 15));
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
    // Fail closed: without the backend-delivered pin there is no way
    // to decide which certificate to trust.
    final expectedFingerprint = _relayFingerprint;

    if (expectedFingerprint == null) {
      return false;
    }

    final socket = await SecureSocket.connect(
      _relayHost!,
      _relayPort!,
      timeout: const Duration(seconds: 15),
      // F-1: standard chain + hostname validation runs first; a
      // CA-issued production certificate connects without this
      // callback ever firing. When validation fails (self-signed
      // relay cert), accept ONLY the exact certificate fingerprint
      // delivered in the authenticated session response, and only
      // while it is still time-valid. Mismatches and missing pins
      // throw a HandshakeException here — never an implicit accept.
      onBadCertificate: (cert) =>
          RelayTlsTrust.acceptBadCertificate(cert, expectedFingerprint),
    );

    _socket = socket;

    // MSG_AUTH {"relay_token": "..."}
    final authPayload = jsonEncode({'relay_token': relayToken});
    socket.add(_jcrFrame(0x03, utf8.encode(authPayload)));

    // The frames we send on this relay connection are all mine: the
    // socket writes are serialized by dart:io, no lock needed.
    await _startProxy();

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
    buffer.add(utf8.encode(
        '${request.method} /$pathWithQuery'.replaceFirst('//', '/')));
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

    final body = await _readBody(request);

    buffer.add(utf8.encode(
        'Content-Length: ${body.length}\r\n\r\n'));
    buffer.add(body);

    // Send request bytes as DATA (E2E-encrypted, relay fix #1), then
    // HALF_CLOSE. The plaintext is chunked before encryption exactly
    // like relay_client.py does, so every DATA envelope fits inside
    // the u16 mux length field no matter how large the upload is.
    final plain = buffer.takeBytes();
    var offset = 0;
    while (offset < plain.length) {
      final end = (offset + _maxDataPlaintext).clamp(0, plain.length);
      _muxSend(
        socket,
        streamId,
        _muxData,
        RelayE2e.encrypt(
          _e2eKey!,
          Uint8List.fromList(plain.sublist(offset, end)),
        ),
      );

      offset = end;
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
        if (_hopHeaders.contains(name.toLowerCase())) return;
        for (final value in values) {
          try {
            request.response.headers.add(name, value);
          } catch (_) {}
        }
      });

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

  void _pumpIncoming(Socket socket) {
    socket.listen(
      (chunk) {
        _framePending.addAll(chunk);
        _drainFrames();
      },
      onError: (_) => _shutdown(),
      onDone: () => _shutdown(),
    );
  }

  /// Bytes received so far but not yet consumed as full JCR1 frames.
  /// Frames can straddle socket chunks, so accumulation survives
  /// across listen() callbacks.
  final List<int> _framePending = [];

  void _drainFrames() {
    while (true) {
      if (_framePending.length < 12) return;

      // 'JCR1'
      if (_framePending[0] != 0x4A ||
          _framePending[1] != 0x43 ||
          _framePending[2] != 0x52 ||
          _framePending[3] != 0x31) {
        // Garbled stream — kill the tunnel.
        _shutdown();
        return;
      }

      final msgType = _framePending[5];
      final payloadLen = (_framePending[8] << 24) |
          (_framePending[9] << 16) |
          (_framePending[10] << 8) |
          _framePending[11];
      final total = 12 + payloadLen;

      if (_framePending.length < total) return; // wait for more bytes

      final payload =
          Uint8List.fromList(_framePending.sublist(12, total));
      _framePending.removeRange(0, total);

      if (msgType == _msgTransport) {
        _drainMux(payload);
      } else if (msgType == 0x04 /* CLOSE */ ||
          msgType == 0x05 /* REJECT */) {
        // Relay ended the session.
        _shutdown();
        return;
      }
    }
  }

  /// Envelope bytes not yet consumed as complete mux envelopes
  /// (envelopes from the laptop can straddle frame boundaries).
  final List<int> _muxPending = [];

  void _drainMux(Uint8List payload) {
    _muxPending.addAll(payload);

    while (_muxPending.length >= 7) {
      final type = _muxPending[0];
      final lenLo = _muxPending[5];
      final lenHi = _muxPending[6];
      final envLen = (lenLo << 8) | lenHi;

      if (_muxPending.length < 7 + envLen) break;

      final streamId = (_muxPending[1] << 24) |
          (_muxPending[2] << 16) |
          (_muxPending[3] << 8) |
          _muxPending[4];

      final data =
          Uint8List.fromList(_muxPending.sublist(7, 7 + envLen));
      _muxPending.removeRange(0, 7 + envLen);

      final pending = _pendingStreams[streamId];
      if (pending == null) continue;

      if (type == _muxData) {
        // Unwrap the laptop's E2E payload (relay fix #1). Anything
        // that fails the integrity check kills the tunnel: the frames
        // we have seen can no longer be trusted.
        final Uint8List plaintext;

        try {
          plaintext = RelayE2e.decrypt(_e2eKey!, data);
        } catch (_) {
          _shutdown();
          return;
        }

        pending.feed(plaintext);
      } else if (type == _muxHalfClose) {
        pending.close();
      } else if (type == _muxAbort) {
        pending.fail('stream aborted');
      }
    }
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
      throw StateError(
          'mux envelope too large: ${envelope.length}');
    }

    socket.add(_jcrFrame(_msgTransport, envelope));
  }

  // ------------------------------------------------------------------
  // Teardown
  // ------------------------------------------------------------------

  Future<void> _shutdown() async {
    final socket = _socket;
    _socket = null;

    final server = _proxyServer;
    _proxyServer = null;

    _e2eKey = null;
    _relayHost = null;
    _relayPort = null;
    _relayFingerprint = null;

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

/// Collects the laptop's HTTP response for one proxied request: the
/// first DATA envelope carries the status line + headers, everything
/// after the first blank line is body streamed until HALF_CLOSE.
class _StreamCompleter {
  final _head = Completer<_ResponseHead>();
  final _body = StreamController<Uint8List>();
  var _headDone = false;
  final _buffer = BytesBuilder();

  _ResponseHead? _parsedHead;

  Completer<_ResponseHead> get head => _head;

  Stream<Uint8List> bodyStream() => _body.stream;

  void feed(Uint8List chunk) {
    if (_headDone) {
      _body.add(chunk);
      return;
    }

    _buffer.add(chunk);
    final raw = _buffer.takeBytes();

    final split = _findHeaderEnd(raw);

    if (split == null) {
      _buffer.add(raw);
      return;
    }

    final headBytes = raw.sublist(0, split);
    final rest = raw.sublist(split);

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

  static int? _findHeaderEnd(Uint8List raw) {
    for (var i = 0; i + 3 < raw.length; i++) {
      if (raw[i] == 13 && raw[i + 1] == 10 && raw[i + 2] == 13 && raw[i + 3] == 10) {
        return i + 4;
      }
    }
    return null;
  }
}

class _ResponseHead {
  final int status;
  final Map<String, List<String>> headers;

  _ResponseHead(this.status, this.headers);
}
