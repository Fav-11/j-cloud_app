// lib/models/api_result.dart
//
// The foundation of D06.
//
// Today every method in ApiService collapses a failure into [], null or
// false. A 403 (path outside an allowed folder), a 402 (plan limit), a
// 503 (laptop cannot reach the online backend) and a dead network all
// arrive at the UI as the same empty list, which is why the app says
// "This folder is empty" when the real answer is "you are not allowed
// in there" or "your subscription lapsed".
//
// This file introduces one small type that carries the reason along
// with the value. It is deliberately plain Dart: no sealed classes, no
// pattern matching, nothing that requires a language version above the
// 2.17 floor currently declared in pubspec.yaml. It can therefore be
// added to the project on its own, before anything else changes.

/// Why a request did not produce a value.
///
/// These are *classes* of failure, not HTTP codes. The UI switches on
/// these; it should never inspect a status code directly.
enum FailureKind {
  /// Could not reach the server at all: no route, DNS failure, socket
  /// error, timeout. Nothing is known about the request's outcome.
  unreachable,

  /// The server answered 401. The credential used for this call is
  /// invalid or expired. Which credential depends on which server was
  /// called, which is what [ApiFailure.scope] records.
  unauthorized,

  /// The server answered 403. The request was understood and refused:
  /// the path is outside every allowed folder, or the device has been
  /// revoked. Re-authenticating will not help.
  forbidden,

  /// The server answered 402, or answered 403 with a plan-related
  /// code. The action is valid but the current plan does not cover it.
  /// This is the only kind that should ever open the upgrade dialog.
  planLimit,

  /// The server answered 404.
  notFound,

  /// The server answered 409. Typically an overwrite that was refused.
  conflict,

  /// The server answered 503. The laptop is up but a dependency is
  /// not, most often the online backend. See [ApiFailure.code] for
  /// which of the sixteen 503 sites in server.py fired.
  unavailable,

  /// The server answered 5xx other than 503.
  serverError,

  /// A 2xx arrived but the body could not be parsed, or was missing a
  /// field the caller requires. A bug on one side or the other.
  malformedResponse,

  /// Anything not covered above.
  unknown,
}

/// Which server, and therefore which of the three tokens, was involved.
///
/// This exists because of D07: a 401 from the laptop means the local
/// token expired and the fix is to re-pair, while a 401 from the online
/// backend means the account session ended and the fix is to log in.
/// Treating them alike signs a user out of their account because their
/// laptop hiccuped.
enum ApiScope {
  /// The laptop server on the LAN or via tunnel. Uses the local token.
  laptop,

  /// The online control backend. Uses the online access token and the
  /// phone refresh token.
  online,

  /// The call never got far enough to matter.
  unknown,
}

/// A failure, with enough detail for the UI to say something true.
class ApiFailure {
  const ApiFailure({
    required this.kind,
    required this.message,
    this.scope = ApiScope.unknown,
    this.statusCode,
    this.code,
    this.cause,
  });

  /// The class of failure. Switch on this, not on [statusCode].
  final FailureKind kind;

  /// A message safe to show a user. Never a stack trace, never a raw
  /// exception string, never a file path from the laptop.
  final String message;

  /// Which server refused, so a 401 can be routed correctly (D07).
  final ApiScope scope;

  /// The HTTP status, when there was one. For logging and triage only.
  final int? statusCode;

  /// A stable machine-readable discriminator from the server body, once
  /// the sixteen 503 sites in server.py carry one (D05). Null until
  /// that server-side change lands.
  final String? code;

  /// The underlying exception, for debug logging. Never shown.
  final Object? cause;

  /// True when the user can plausibly fix this by retrying later.
  bool get isTransient =>
      kind == FailureKind.unreachable ||
      kind == FailureKind.unavailable ||
      kind == FailureKind.serverError;

  /// True when the correct response is to offer an upgrade rather than
  /// report an error.
  bool get isPlanLimit => kind == FailureKind.planLimit;

  /// True when the session must be repaired before anything else will
  /// work. Pair with [scope] to decide *which* session.
  bool get isAuthProblem => kind == FailureKind.unauthorized;

  @override
  String toString() =>
      'ApiFailure(${kind.name}, scope: ${scope.name}, '
      'status: $statusCode, code: $code, message: $message)';
}

/// The result of an API call: either a value, or a reason there isn't one.
///
/// Construct with [ApiResult.success] or [ApiResult.failure]. Read with
/// [isSuccess] / [data] / [failure], or with [fold] when both branches
/// need handling in one expression.
class ApiResult<T> {
  const ApiResult._({this.data, this.failure}) ;

  /// A successful call carrying [value].
  factory ApiResult.success(T value) => ApiResult<T>._(data: value);

  /// A failed call carrying [reason].
  factory ApiResult.failure(ApiFailure reason) =>
      ApiResult<T>._(failure: reason);

  /// Convenience for the most common failure shape.
  factory ApiResult.error(
    FailureKind kind,
    String message, {
    ApiScope scope = ApiScope.unknown,
    int? statusCode,
    String? code,
    Object? cause,
  }) =>
      ApiResult<T>._(
        failure: ApiFailure(
          kind: kind,
          message: message,
          scope: scope,
          statusCode: statusCode,
          code: code,
          cause: cause,
        ),
      );

  /// The value, or null when this is a failure.
  final T? data;

  /// The reason, or null when this is a success.
  final ApiFailure? failure;

  bool get isSuccess => failure == null;

  bool get isFailure => failure != null;

  /// The value, or [fallback] on failure. Use when the caller genuinely
  /// does not care why — which should be rare, since caring why is the
  /// entire point of this type.
  T orElse(T fallback) => isSuccess ? (data as T) : fallback;

  /// Handle both branches in one expression.
  R fold<R>({
    required R Function(T value) onSuccess,
    required R Function(ApiFailure reason) onFailure,
  }) {
    if (isSuccess) return onSuccess(data as T);
    return onFailure(failure!);
  }

  /// Transform the value, preserving any failure untouched.
  ApiResult<R> map<R>(R Function(T value) transform) {
    if (isSuccess) return ApiResult<R>.success(transform(data as T));
    return ApiResult<R>.failure(failure!);
  }

  /// Re-type a failure for a different value type. Throws if called on
  /// a success, because that would silently discard the value.
  ApiResult<R> castFailure<R>() {
    final reason = failure;
    if (reason == null) {
      throw StateError('castFailure() called on a successful ApiResult');
    }
    return ApiResult<R>.failure(reason);
  }

  @override
  String toString() =>
      isSuccess ? 'ApiResult.success($data)' : 'ApiResult.failure($failure)';
}

/// Maps an HTTP status to a [FailureKind].
///
/// Kept in one place so every method in ApiService classifies failures
/// identically. [planLimitCodes] lets a caller treat specific 403 body
/// codes as plan limits rather than hard refusals, since the laptop
/// server currently signals some plan gates with 403.
FailureKind failureKindForStatus(int status, {String? bodyCode}) {
  if (bodyCode != null && _planLimitCodes.contains(bodyCode)) {
    return FailureKind.planLimit;
  }

  switch (status) {
    case 401:
      return FailureKind.unauthorized;
    case 402:
      return FailureKind.planLimit;
    case 403:
      return FailureKind.forbidden;
    case 404:
      return FailureKind.notFound;
    case 409:
      return FailureKind.conflict;
    case 503:
      return FailureKind.unavailable;
  }

  if (status >= 500) return FailureKind.serverError;

  return FailureKind.unknown;
}

/// Body codes that mean "your plan does not cover this" even when the
/// status is 403. Extend as the server-side codes land (D05).
const Set<String> _planLimitCodes = <String>{
  'plan_limit',
  'quota_exceeded',
  'upgrade_required',
};

/// Default user-facing text for a failure kind, so no two screens
/// invent different wording for the same condition.
String defaultMessageFor(FailureKind kind, {ApiScope scope = ApiScope.unknown}) {
  switch (kind) {
    case FailureKind.unreachable:
      return scope == ApiScope.laptop
          ? 'Cannot reach your laptop. Check it is on and on the same network.'
          : 'No connection. Check your internet and try again.';
    case FailureKind.unauthorized:
      return scope == ApiScope.laptop
          ? 'This laptop needs to be paired again.'
          : 'Your session expired. Please log in again.';
    case FailureKind.forbidden:
      return 'This folder is not shared with My Cloud.';
    case FailureKind.planLimit:
      return 'Your plan does not include this.';
    case FailureKind.notFound:
      return 'That file or folder no longer exists.';
    case FailureKind.conflict:
      return 'A file with that name is already there.';
    case FailureKind.unavailable:
      return 'Your laptop is up but cannot reach My Cloud right now.';
    case FailureKind.serverError:
      return 'Something went wrong on the server. Try again shortly.';
    case FailureKind.malformedResponse:
      return 'The server sent something unexpected.';
    case FailureKind.unknown:
      return 'Something went wrong.';
  }
}
