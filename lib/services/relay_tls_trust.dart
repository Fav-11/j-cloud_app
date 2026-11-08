// lib/services/relay_tls_trust.dart
//
// F-1: trust decision for the relay's TLS certificate.
//
// The relay serves either a CA-issued certificate in production or a
// self-signed one. The phone learns which exact certificate to trust
// from the online backend: the session-creation response (an
// authenticated HTTPS call) carries `relay_tls_fingerprint`, the
// SHA-256 of the relay certificate's DER encoding, alongside the
// relay host and port it belongs to.
//
// Connection rule (fail closed):
//
//   * Standard chain + hostname validation passes (CA-issued cert, the
//     Let's Encrypt production relay) → the connection proceeds without
//     the pin ever being consulted. A missing fingerprint is fine here.
//   * Validation fails (self-signed cert) → the certificate is
//     accepted only when its SHA-256 equals the expected fingerprint
//     AND it is still inside its validity window. Expired certificates
//     are rejected even with a matching pin.
//   * Validation fails AND no usable fingerprint → refused. The app
//     never falls back to accepting arbitrary certificates, so a
//     missing pin still fails closed on an untrusted certificate.
//
// The pin is therefore a FALLBACK for self-signed deployments, not a
// prerequisite. Requiring it unconditionally made a CA-issued relay
// unpairable (every session was created and immediately abandoned),
// and pinned a Let's Encrypt leaf that rotates every 60-90 days.
//
// Rotation of a SELF-SIGNED certificate is still an explicit trusted
// update: ops replaces the certificate and updates
// RELAY_TLS_FINGERPRINT on the backend; the next session creation
// delivers the new pin. No client-side trust store, no silent
// re-pinning. CA-issued certificates need no pin rotation at all.

import 'dart:io';

import 'package:crypto/crypto.dart';

class RelayTlsTrust {
  RelayTlsTrust._();

  /// Normalizes a fingerprint to 64 lowercase hex characters.
  ///
  /// Accepts bare or colon-separated hex ("4a:3b:…"). Returns null for
  /// anything absent or malformed, so a bad value can never act as a
  /// wildcard pin.
  static String? normalizeFingerprint(String? raw) {
    final compact = (raw ?? '').trim().toLowerCase().replaceAll(':', '');

    if (compact.length != 64) return null;
    if (!RegExp(r'^[0-9a-f]+$').hasMatch(compact)) return null;

    return compact;
  }

  /// SHA-256 of the certificate's DER bytes, lowercase hex.
  static String fingerprint(X509Certificate cert) =>
      sha256.convert(cert.der).toString();

  /// True when the certificate is currently inside its validity window.
  static bool isTimeValid(X509Certificate cert) {
    final now = DateTime.now();
    return now.isAfter(cert.startValidity) && now.isBefore(cert.endValidity);
  }

  /// The `onBadCertificate` decision for a relay connection.
  ///
  /// [expectedFingerprint] is the backend-delivered pin (raw form is
  /// fine; it is normalized here). Standard TLS validation has already
  /// failed when this runs, so the ONLY way through is an exact,
  /// time-valid fingerprint match. A missing or malformed pin rejects
  /// everything — which is what keeps a CA-validated deployment safe
  /// without a pin: this callback is the only fallback path.
  static bool acceptBadCertificate(
    X509Certificate cert,
    String? expectedFingerprint,
  ) {
    final pin = normalizeFingerprint(expectedFingerprint);

    if (pin == null) return false;

    return isTimeValid(cert) && fingerprint(cert) == pin;
  }
}
