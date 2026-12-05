// test/secure_pairing_submit_timeout_test.dart
//
// Regression tests for the /api/v1/system/pair submit timeout.
//
// finishSecurePairing() POSTs to the laptop and, on a cut-off, must say the
// outcome is unknown rather than claiming the laptop was unreachable. The
// laptop's /system/pair completes strictly more work than a Resume claim
// (online refresh, device registration, superseded-session cleanup, two token
// writes) and a reply can be lost after that work is finished -- measured end
// to end at 42.7s on 2026-12-05 (see the backend repo's
// PAIR_SYSTEM_PAIR_TIMEOUT_FIX_DESIGN.md section 1). A 20s budget cut a
// healthy pairing off mid-flight on the phone while the laptop was still
// writing intent, so the bound now has to clear the measured worst case while
// remaining a bound (Decisions 22 and 23, E-4).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/api_service.dart';

import 'support/fake_secure_storage.dart';

const String _pairBase = 'http://laptop.test';
const String _pairPath = '/api/v1/system/pair';

String _validFingerprint = 'a' * 64; // 64 lowercase hex chars
const String _validLocalToken = 'local-session-token';
const String _accountId = 'account-1';

/// The laptop's measured worst case for one submit, rounded up. A budget
/// below this interrupted work that was going to succeed.
const int _measuredWorstCaseSeconds = 43;

/// Still a bound: long enough to clear the work, short enough that a phone
/// cannot hold a pairing session open indefinitely.
const int _ceilingSeconds = 120;

/// A scripted response, optionally held back for [delay] before delivery,
/// so a test can prove the submit budget that is actually in force.
class _Delivery {
  const _Delivery(this.delay, this.response);

  static Object delayed(Duration delay, http.Response response) =>
      _Delivery(delay, response);

  final Duration delay;
  final http.Response response;
}

/// Scripted http.Client for the laptop pairing endpoint.
class _PairingClient extends http.BaseClient {
  final List<http.Request> requests = <http.Request>[];

  final List<Object> _queue = <Object>[];

  void enqueue(Object step) => _queue.add(step);

  void ok() {
    _queue.add(http.Response(
      jsonEncode(<String, dynamic>{
        'local_token': _validLocalToken,
        'cert_sha256': _validFingerprint,
      }),
      200,
      headers: const <String, String>{'content-type': 'application/json'},
    ));
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request as http.Request);

    if (_queue.isEmpty) {
      return http.StreamedResponse(
        Stream<List<int>>.fromIterable(<List<int>>[]),
        404,
        request: request,
      );
    }

    final step = _queue.removeAt(0);

    if (step is Exception) throw step;

    final _Delivery? delivery = step is _Delivery ? step : null;

    if (delivery != null) {
      await Future<void>.delayed(delivery.delay);
    }

    final response =
        delivery != null ? delivery.response : step as http.Response;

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

  late _PairingClient client;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    setUpSecureStorageMock();

    client = _PairingClient();

    ApiService.simulateColdStartForTesting();
    ApiService.setPairingClientForTesting(client);
    ApiService.setPairingStateForTesting(
      base: _pairBase,
      sessionId: 'session-1',
      fingerprint: _validFingerprint,
      expectedCode: '123456',
    );

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'last_signed_in_online_user_id',
      _accountId,
    );

    // finishSecurePairing() requires an online token (hasOnlineToken); the
    // pairing timeout tests exercise the submit budget, not the auth gate.
    ApiService.setAuthStateForTesting(onlineToken: 'test-online-token');
  });

  tearDown(() {
    ApiService.setPairingClientForTesting(null);
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
  });

  // ---------------------------------------------------------------
  // 1. A cut-off submit is an unknown outcome, not "unreachable".
  // ---------------------------------------------------------------

  test('a cut-off submit is not reported as the laptop being unreachable',
      () async {
    client.enqueue(TimeoutException('laptop did not reply in time'));

    expect(await ApiService.finishSecurePairing('123456'), isFalse);

    expect(
      ApiService.lastPairError,
      contains('did not reply in time'),
    );

    // /pair/start on this same pinned connection already proved the laptop
    // answers, so claiming it could not be reached would contradict the flow.
    expect(
      ApiService.lastPairError,
      isNot(contains('Could not reach your laptop')),
    );
  });

  test('a cut-off submit tells the user the outcome is unknown', () async {
    client.enqueue(TimeoutException('laptop did not reply in time'));

    expect(await ApiService.finishSecurePairing('123456'), isFalse);

    // The two observations that settle the outcome, and the promise that
    // nothing was repeated automatically.
    expect(ApiService.lastPairError, contains('not known whether pairing'));
    expect(ApiService.lastPairError, contains('shows your files'));
    expect(ApiService.lastPairError, contains('Start pairing again'));
    expect(ApiService.lastPairError, contains('Nothing was repeated'));
  });

  test('a cut-off submit leaves Resume available rather than a restart',
      () async {
    client.enqueue(TimeoutException('laptop did not reply in time'));

    expect(await ApiService.finishSecurePairing('123456'), isFalse);

    // The pairing draft is untouched, so Resume is still the honest next
    // step; "start over" would discard a pairing that may have succeeded.
    expect(ApiService.lastPairNeedsRestart, isFalse);
  });

  test('a cut-off submit establishes no local session', () async {
    client.enqueue(TimeoutException('laptop did not reply in time'));

    expect(await ApiService.finishSecurePairing('123456'), isFalse);

    // No reply arrived, so no local token or pinned connection may be
    // recorded as if it had.
    expect(ApiService.localTokenForTesting, isNull);
  });

  // ---------------------------------------------------------------
  // 2. A genuine transport failure is still "unreachable".
  // ---------------------------------------------------------------

  test('a transport failure is still reported as the laptop being unreachable',
      () async {
    client.enqueue(const SocketException('connection refused'));

    expect(await ApiService.finishSecurePairing('123456'), isFalse);

    expect(
      ApiService.lastPairError,
      'Could not reach your laptop. Make sure My Cloud Server is running, '
      'then try again.',
    );

    // The distinction is the fix: a refused connection is a clean failure,
    // a cut-off is not.
    expect(ApiService.lastPairError, isNot(contains('did not reply in time')));
    expect(ApiService.lastPairNeedsRestart, isFalse);
  });

  // ---------------------------------------------------------------
  // 3. The budget clears the measured worst case, and stays a budget.
  // ---------------------------------------------------------------

  test('the submit budget is at least the laptop\'s measured worst case',
      () async {
    final seconds = ApiService.pairingSubmitTimeoutForTesting.inSeconds;

    expect(
      seconds,
      greaterThanOrEqualTo(_measuredWorstCaseSeconds),
      reason: 'a 20s budget cut off a pairing that needed 42.7s; the bound '
          'must clear the work it is bounding, not interrupt it',
    );
  });

  test('the submit budget is still a bounded timeout', () async {
    final duration = ApiService.pairingSubmitTimeoutForTesting;

    expect(
      duration,
      isNot(Duration.zero),
      reason: 'the fix is a longer budget, not the removal of the budget',
    );

    expect(
      duration.inSeconds,
      lessThanOrEqualTo(_ceilingSeconds),
      reason: 'a phone must not be able to hold a pairing session open '
          'indefinitely',
    );
  });

  // ---------------------------------------------------------------
  // 4. The budget is actually applied at the call site.
  // ---------------------------------------------------------------

  test('a laptop slower than the old 20s budget no longer cuts off', () async {
    // This is the production bug: the laptop answered, but only after the
    // phone's 20s budget had expired, so the phone reported a failure while
    // the laptop's own log showed the pairing committing. Driving the reply
    // past the OLD budget and no further proves the bound in force now
    // clears it. It is deliberately slow -- 21s -- because a 60s budget
    // cannot be demonstrated any faster without inventing a knob that only
    // exists to make this test quick.
    client.enqueue(_Delivery.delayed(
      const Duration(seconds: 21),
      http.Response(
        jsonEncode(<String, dynamic>{
          'local_token': _validLocalToken,
          'cert_sha256': _validFingerprint,
        }),
        200,
        headers: const <String, String>{'content-type': 'application/json'},
      ),
    ));

    expect(await ApiService.finishSecurePairing('123456'), isTrue);

    expect(ApiService.localTokenForTesting, _validLocalToken);
    expect(ApiService.lastPairError, isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('a submit the laptop answers promptly still succeeds', () async {
    // Sanity for the harness: a normal reply still succeeds, so the timeout
    // cases above are exercising the cut-off path and not a broken setup.
    client.ok();

    expect(await ApiService.finishSecurePairing('123456'), isTrue);

    expect(ApiService.localTokenForTesting, _validLocalToken);

    final submit = client.requests.where(
      (r) => r.url.path == _pairPath,
    );

    expect(submit, hasLength(1));
  });
}
