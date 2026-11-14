// lib/services/laptop_trust.dart
//
// S9: trust for the laptop's own HTTPS certificate on Wi-Fi.
//
// The laptop makes its own certificate (Stage 1). No public authority
// signs it, so the phone cannot check it the normal way. Instead the
// phone remembers the certificate's SHA-256 fingerprint (the "pin")
// once check-code pairing has proved it belongs to the laptop the
// user is looking at. After that:
//
//  * Port 8443 trusts no certificate authority at all (S9 follow-up).
//    Every certificate there, even one the phone would normally
//    trust, is accepted ONLY if its fingerprint equals the pin.
//  * Every other address (online service, tunnel, payments) is
//    connected and checked the normal way, unchanged.
//  * A laptop whose certificate changes is refused until the phone
//    pairs again.
//
// The pin is saved in secure storage only after pairing succeeds.
//
// Video: video_player plays through the phone's own media player,
// which cannot use this check. LanVideoRelay passes the video through
// a small server on this phone (127.0.0.1 only, random port, secret
// path); the hop to the laptop uses the check above.

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../utils/app_log.dart';

class LaptopTrust {
  LaptopTrust._();

  /// The laptop's HTTPS port (server.py LAN_HTTPS_PORT).
  static const int lanPort = 8443;

  static const FlutterSecureStorage _storage = FlutterSecureStorage();

  static const String _pinKey = 'laptop_cert_sha256';

  static String? _pin;

  /// The paired laptop's certificate fingerprint (64 lowercase hex).
  static String? get pin => _pin;

  static bool get hasPin => _pin != null;

  /// TESTING SEAM: forget the cached pin WITHOUT touching the value in
  /// secure storage, so a test can exercise the load() path as a fresh
  /// process launch would.
  static void forgetPinForTesting() {
    _pin = null;
  }

  /// Reads the saved pin. Safe to call more than once.
  static Future<void> load() async {
    String? value;

    try {
      value = await _storage.read(key: _pinKey);
    } catch (e) {
      AppLog.e('LaptopTrust', 'Could not read laptop pin', error: e);
      value = null;
    }

    _pin = (value != null && isHex(value, 32)) ? value.toLowerCase() : null;
  }

  /// Saves a pin proved by check-code pairing. False if storage failed.
  static Future<bool> savePin(String fingerprint) async {
    final value = fingerprint.toLowerCase();

    if (!isHex(value, 32)) return false;

    try {
      await _storage.write(key: _pinKey, value: value);
    } catch (e) {
      AppLog.e('LaptopTrust', 'Could not save laptop pin', error: e);
      return false;
    }

    _pin = value;

    return true;
  }

  /// SHA-256 of a certificate's DER bytes, as lowercase hex.
  static String fingerprint(List<int> der) => sha256.convert(der).toString();

  /// True when [value] is exactly [byteCount] bytes of hex.
  static bool isHex(String value, int byteCount) {
    if (value.length != byteCount * 2) return false;

    return RegExp(r'^[0-9a-fA-F]+$').hasMatch(value);
  }

  static List<int> hexToBytes(String hex) {
    final out = <int>[];

    for (var i = 0; i + 1 < hex.length; i += 2) {
      out.add(int.parse(hex.substring(i, i + 2), radix: 16));
    }

    return out;
  }

  static String bytesToHex(List<int> bytes) {
    final buffer = StringBuffer();

    for (final b in bytes) {
      buffer.write((b & 0xff).toRadixString(16).padLeft(2, '0'));
    }

    return buffer.toString();
  }

  /// [count] bytes from the secure random source.
  static List<int> randomBytes(int count) {
    final random = Random.secure();

    return List<int>.generate(count, (_) => random.nextInt(256));
  }

  /// The normal rule: port 8443 and the saved pin, nothing else.
  static bool acceptPinned(X509Certificate cert, String host, int port) {
    final saved = _pin;

    if (port != lanPort || saved == null) return false;

    return fingerprint(cert.der) == saved;
  }

  /// Trusts no certificate authority, so every certificate on port
  /// 8443 reaches the app's own check.
  static final SecurityContext _laptopContext =
      SecurityContext(withTrustedRoots: false);

  /// Makes [client] connect to port 8443 with [_laptopContext] and
  /// accept a certificate there only if [accept] says so. Before this,
  /// the app's check ran only for certificates the phone did not
  /// already trust. Every other address connects as HttpClient
  /// normally would, using [normalContext] (null = the system's).
  static void useOwnCheck(
    HttpClient client,
    bool Function(X509Certificate cert, String host) accept, {
    SecurityContext? normalContext,
  }) {
    client.connectionFactory = (Uri url, String? proxyHost, int? proxyPort) {
      final secure = url.scheme == 'https';

      if (secure && url.port == lanPort) {
        // The laptop is on this Wi-Fi: always direct, never a proxy.
        return SecureSocket.startConnect(
          url.host,
          url.port,
          context: _laptopContext,
          onBadCertificate: (X509Certificate cert) => accept(cert, url.host),
        );
      }

      if (proxyHost != null && proxyPort != null) {
        // HttpClient sets up the proxy tunnel itself on this socket.
        return Socket.startConnect(proxyHost, proxyPort);
      }

      if (secure) {
        return SecureSocket.startConnect(
          url.host,
          url.port,
          context: normalContext,
        );
      }

      return Socket.startConnect(url.host, url.port);
    };
  }

  /// A client that accepts port 8443 only with [expected]. Used for
  /// the last pairing step, before the pin is saved.
  static HttpClient clientPinnedTo(String expected) {
    final client = HttpClient();

    client.connectionTimeout = const Duration(seconds: 5);

    client.badCertificateCallback = (cert, host, port) =>
        port == lanPort && fingerprint(cert.der) == expected;

    useOwnCheck(client, (cert, host) => fingerprint(cert.der) == expected);

    return client;
  }

  /// A client for finding and starting pairing: accepts any
  /// certificate on port 8443 and records each one it saw per host.
  /// Nothing secret is ever sent with this client.
  static HttpClient clientRecordingInto(Map<String, Set<String>> seen) {
    final client = HttpClient();

    client.connectionTimeout = const Duration(seconds: 3);

    client.badCertificateCallback = (cert, host, port) {
      if (port != lanPort) return false;

      seen.putIfAbsent(host, () => <String>{}).add(fingerprint(cert.der));

      return true;
    };

    useOwnCheck(client, (cert, host) {
      seen.putIfAbsent(host, () => <String>{}).add(fingerprint(cert.der));

      return true;
    });

    return client;
  }
}

/// Installed in main(): every HttpClient in the app (package:http,
/// dio, Image.network) uses the pinned rule.
class LaptopHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);

    client.badCertificateCallback = LaptopTrust.acceptPinned;

    LaptopTrust.useOwnCheck(
      client,
      (cert, host) => LaptopTrust.acceptPinned(cert, host, LaptopTrust.lanPort),
      normalContext: context,
    );

    return client;
  }
}

/// Passes a laptop video through 127.0.0.1 so the phone's media player
/// can play it. Only the player's own Authorization and Range headers
/// are passed on; nothing is stored.
class LanVideoRelay {
  LanVideoRelay._();

  static HttpServer? _server;
  static HttpClient? _client;
  static String? _secret;
  static final Map<String, Uri> _routes = <String, Uri>{};

  static const List<String> _passUp = <String>[
    HttpHeaders.authorizationHeader,
    HttpHeaders.rangeHeader,
    HttpHeaders.ifRangeHeader,
    HttpHeaders.acceptHeader,
  ];

  static const List<String> _passDown = <String>[
    HttpHeaders.contentTypeHeader,
    HttpHeaders.contentRangeHeader,
    HttpHeaders.acceptRangesHeader,
    HttpHeaders.contentEncodingHeader,
    HttpHeaders.cacheControlHeader,
    HttpHeaders.lastModifiedHeader,
    HttpHeaders.etagHeader,
  ];

  /// A 127.0.0.1 address that plays [upstream].
  static Future<Uri> open(Uri upstream) async {
    await _start();

    final id = LaptopTrust.bytesToHex(LaptopTrust.randomBytes(16));

    _routes[id] = upstream;

    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: _server!.port,
      path: '/$_secret/$id',
    );
  }

  /// Forget an address from [open]. Other addresses are unaffected.
  static void close(String relayUrl) {
    final uri = Uri.tryParse(relayUrl);

    if (uri == null || uri.pathSegments.length != 2) return;

    _routes.remove(uri.pathSegments[1]);
  }

  static Future<void> _start() async {
    if (_server != null) return;

    _secret = LaptopTrust.bytesToHex(LaptopTrust.randomBytes(32));

    final client = HttpClient();
    client.badCertificateCallback = LaptopTrust.acceptPinned;
    LaptopTrust.useOwnCheck(
      client,
      (cert, host) => LaptopTrust.acceptPinned(cert, host, LaptopTrust.lanPort),
    );
    client.autoUncompress = false;
    client.connectionTimeout = const Duration(seconds: 10);
    _client = client;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;

    server.listen(
      _handle,
      onError: (Object e) {
        AppLog.e('LanVideoRelay', 'Relay stopped', error: e);
      },
    );
  }

  static Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final segments = request.uri.pathSegments;

    final upstream = (segments.length == 2 && segments[0] == _secret)
        ? _routes[segments[1]]
        : null;

    final method = request.method;

    if (upstream == null || (method != 'GET' && method != 'HEAD')) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }

    try {
      final out = await _client!.openUrl(method, upstream);

      for (final name in _passUp) {
        final value = request.headers.value(name);
        if (value != null) out.headers.set(name, value);
      }

      final reply = await out.close();

      response.statusCode = reply.statusCode;

      for (final name in _passDown) {
        final value = reply.headers.value(name);
        if (value != null) response.headers.set(name, value);
      }

      if (reply.contentLength >= 0) {
        response.contentLength = reply.contentLength;
      }

      await reply.pipe(response);
    } catch (e) {
      // The player closed the stream (seek, back), or the laptop went
      // away. Neither needs more than a log line.
      AppLog.d('LanVideoRelay', 'Stream ended: $e');

      try {
        await response.close();
      } catch (_) {}
    }
  }
}
