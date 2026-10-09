// lib/utils/app_log.dart
//
// Debug-only logging for My Cloud / J-Cloud.
//
// Purpose (audit ref: S3 / D34)
// ----------------------------
// The project currently emits 67 `avoid_print` diagnostics, every one of them a bare
// `print(...)`. `print` is a problem in a shipped app for three reasons:
//
//   1. It writes to stdout in release builds too. On Android that goes to logcat, where
//      any app with READ_LOGS (or anyone with adb, or any on-device log collector) can
//      read it. Several of these call sites print response bodies and request paths --
//      i.e. file names, directory layout, and in a few places token-bearing failures.
//   2. It is unconditional, so it costs string interpolation on every call even when
//      nobody is listening.
//   3. It carries no level, no tag, and no timestamp, so the output is unfilterable.
//
// This file replaces `print` with a gate that compiles away in release, and routes to
// `dart:developer`'s `log`, which Flutter DevTools and `flutter logs` both understand.
//
// Why not just silence the lint
// -----------------------------
// Adding `avoid_print: ignore` to analysis_options.yaml would take the count to ~1 without
// changing what the app actually does in a user's hands. The diagnostics are correct; the
// code is what needs to change. analysis_options.yaml stays untouched.
//
// Dart language level
// -------------------
// pubspec.yaml declares `sdk: ">=2.17.0 <4.0.0"`, so this file deliberately avoids
// Dart 3 features: no sealed classes, no patterns, no enhanced-enum members.
//
// Usage
// -----
//   import '../utils/app_log.dart';
//
//   AppLog.d('ApiService', 'resolveActiveUrl -> $url');
//   AppLog.i('Auth', 'login succeeded');
//   AppLog.w('ApiService', 'unexpected status ${response.statusCode}');
//   AppLog.e('ApiService', 'upload failed', error: e, stackTrace: s);
//
// Rules for the conversion sweep
// ------------------------------
//   * `print('X: $y')`  ->  `AppLog.d('<Tag>', '$y')` where <Tag> is the class name.
//   * A `print` inside a `catch` block becomes `AppLog.e(..., error: e)`.
//   * A `print` of a raw HTTP response body becomes `AppLog.body(...)`, which truncates.
//   * Never log a token, password, or Authorization header. Use `AppLog.redact()`.
//   * `print`s that already sit inside an `if (kDebugMode)` guard still get converted --
//     the guard is then redundant and should be removed, not kept.

import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';

/// Severity of a log record. Ordered least to most severe.
enum LogLevel { debug, info, warn, error }

/// Debug-only, tagged logger.
///
/// Every method is a no-op when [kDebugMode] is false. Because `kDebugMode` is a
/// compile-time constant, the Dart compiler tree-shakes these bodies out of release
/// builds entirely -- the message expression is never even evaluated.
class AppLog {
  AppLog._();

  /// Master switch. Debug builds only, and can be turned off in debug too when you
  /// want a quiet console while chasing something specific.
  static bool enabled = kDebugMode;

  /// Records below this level are dropped. Raise to [LogLevel.warn] to see only problems.
  static LogLevel minLevel = LogLevel.debug;

  /// Max characters kept when logging an HTTP body via [body].
  static int maxBodyChars = 512;

  // ---------------------------------------------------------------------------
  // Level helpers
  // ---------------------------------------------------------------------------

  /// Verbose/diagnostic detail. The default replacement for a bare `print`.
  static void d(String tag, Object? message) {
    _write(LogLevel.debug, tag, message, null, null);
  }

  /// A notable, expected event: signed in, laptop discovered, upload queued.
  static void i(String tag, Object? message) {
    _write(LogLevel.info, tag, message, null, null);
  }

  /// Something unexpected that the app recovered from.
  static void w(String tag, Object? message) {
    _write(LogLevel.warn, tag, message, null, null);
  }

  /// A failure. Pass the caught object as [error] rather than interpolating it, so
  /// DevTools can render it separately from the message.
  static void e(
    String tag,
    Object? message, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    _write(LogLevel.error, tag, message, error, stackTrace);
  }

  // ---------------------------------------------------------------------------
  // Specialised helpers
  // ---------------------------------------------------------------------------

  /// Log an HTTP response body, truncated to [maxBodyChars].
  ///
  /// Several existing call sites print entire response bodies. Those can be large and
  /// can contain user file listings, so they are capped here rather than at each site.
  static void body(String tag, String label, String? responseBody) {
    if (!_shouldLog(LogLevel.debug)) {
      return;
    }
    final String text = responseBody ?? '<null>';
    final String shown = text.length <= maxBodyChars
        ? text
        : '${text.substring(0, maxBodyChars)}… (${text.length} chars total)';
    _write(LogLevel.debug, tag, '$label $shown', null, null);
  }

  /// Log an HTTP exchange in one line: `GET /api/v1/files/browse -> 200`.
  static void http(String tag, String method, Object? url, int? statusCode) {
    if (!_shouldLog(LogLevel.debug)) {
      return;
    }
    final String status = statusCode == null ? '(no response)' : '$statusCode';
    _write(LogLevel.debug, tag, '$method $url -> $status', null, null);
  }

  /// Reduce a secret to a shape you can compare across runs without exposing it.
  ///
  /// Returns e.g. `len=184 …a19f`. Use this if you genuinely need to confirm *which*
  /// token was sent. Never log a token in full, in any build.
  static String redact(String? secret) {
    if (secret == null) {
      return '<null>';
    }
    if (secret.isEmpty) {
      return '<empty>';
    }
    if (secret.length <= 4) {
      return 'len=${secret.length} …****';
    }
    return 'len=${secret.length} …${secret.substring(secret.length - 4)}';
  }

  // ---------------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------------

  static bool _shouldLog(LogLevel level) {
    return enabled && level.index >= minLevel.index;
  }

  static void _write(
    LogLevel level,
    String tag,
    Object? message,
    Object? error,
    StackTrace? stackTrace,
  ) {
    if (!_shouldLog(level)) {
      return;
    }
    developer.log(
      '${_prefix(level)} ${message ?? '<null>'}',
      name: tag,
      level: _developerLevel(level),
      error: error,
      stackTrace: stackTrace,
    );
  }

  static String _prefix(LogLevel level) {
    switch (level) {
      case LogLevel.debug:
        return '[D]';
      case LogLevel.info:
        return '[I]';
      case LogLevel.warn:
        return '[W]';
      case LogLevel.error:
        return '[E]';
    }
  }

  // Maps onto the `package:logging` Level values that dart:developer expects.
  static int _developerLevel(LogLevel level) {
    switch (level) {
      case LogLevel.debug:
        return 500; // FINE
      case LogLevel.info:
        return 800; // INFO
      case LogLevel.warn:
        return 900; // WARNING
      case LogLevel.error:
        return 1000; // SEVERE
    }
  }
}
