// lib/services/http_pool.dart
//
// Phase 1 (F1): one long-lived HTTP client for the whole app.
//
// The `http` package's top-level helpers (`http.get`, `http.post`, ...)
// construct and close a whole `Client` per call. The app issues 6-8
// requests at startup and 3-4 per screen refresh, so until now every
// tap paid its own TCP connect and TLS handshake. Performance review:
// <https://pub.dev/packages/http> recommends keeping one client for
// repeated requests to the same server.
//
// Security invariants (PERFORMANCE_REVIEW.md §8.1 - must hold):
//
//  * Created lazily. main.dart installs `LaptopHttpOverrides` BEFORE the
//    first request happens, so this client - and every connection it
//    later opens - is created through that override and therefore uses
//    the S9 pinned rule: port 8443 accepts only the paired laptop's
//    certificate; every other address is validated the normal way.
//    Nothing here changes which certificate a connection accepts.
//  * Origin-scoped by construction. dart:io's HttpClient pools idle
//    sockets per host:port, so a socket opened to the laptop can never
//    be reused for the online backend or for a tunnel host. This class
//    carries NO default headers: the Authorization token stays
//    per-request (see `ApiService._authHeaders` and
//    `OnlineService._headers`), so no token can travel to the wrong
//    authority.
//  * Ephemeral verification clients (LaptopTrust.clientPinnedTo /
//    clientRecordingInto / pairing flow) stay separate and closed; they
//    must never touch this pool. OnlineService's B1 requests and the
//    background-isolate push claim keep their own redirect-disabled
//    clients, and RelayService is out of scope for the pool.
//  * invalidate() closes the client when the session or the trusted
//    laptop identity changes (clearSession, forced sign-out, new pin),
//    so no socket that was opened under an old credential or an old
//    pin outlives it (§8.5.5).
//
// The relay's stored connections and the video relay (LanVideoRelay)
// do not use package:http and are untouched.

import 'package:http/http.dart' as http;

class HttpPool {
  HttpPool._();

  static http.Client? _client;

  /// The app-wide client. Created on first use, after
  /// `HttpOverrides.global` is set in main(), so it inherits the
  /// laptop-certificate pinning rule.
  static http.Client get client {
    final existing = _client;

    if (existing != null) return existing;

    final fresh = http.Client();

    _client = fresh;

    return fresh;
  }

  /// Drops the client and its pooled sockets. The next request after
  /// this opens a fresh connection through the current override,
  /// pin, and base URL.
  ///
  /// close() without force lets any in-flight request finish and
  /// closes idle (keep-alive) sockets; the caller is tearing down a
  /// session, so a concurrently failing request is expected and is
  /// handled by the request site's own catch.
  static void invalidate() {
    final old = _client;

    _client = null;

    old?.close();
  }

  /// TESTING SEAM: replaces the pooled client so tests can control
  /// every HTTP response without touching the network. After calling
  /// this, `HttpPool.client` returns `client` until `invalidate()` or
  /// another `setClientForTesting` call.
  static void setClientForTesting(http.Client client) {
    _client = client;
  }
}
