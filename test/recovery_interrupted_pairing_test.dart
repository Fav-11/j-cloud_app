// test/recovery_interrupted_pairing_test.dart
//
// Two regressions from the interrupted-pairing flow:
//
// 1. A deliberate REPLACEMENT must not mint a new phone identity.
//    startSecurePairing(replaceAttemptId:) used to clear the draft
//    before the replacement was confirmed, so the account-side
//    existence lookup then asked about a phone id no row existed for
//    while the real interrupted attempt stayed under the old one -
//    seen on the device as a lookup with phone_device_id=7e7a5b5a...
//    against a row carrying 60684bed... (Package D section 4 F). The
//    draft is what ties this phone to the attempt the account holds,
//    so it must survive a replacement start.
//
// 2. A Resume TIMEOUT is an unknown outcome, not a failure.
//    The laptop ends the account's other laptop sessions and mints the
//    local session before it answers, so a lost reply can follow
//    finished work. lastPairError must say the outcome is unknown and
//    must never be the "could not reach your laptop" message whose
//    natural next action is a retry against pairing that may already
//    have succeeded (Decisions 22 and 23, E-4).
//
// Local evidence only: no device, no LAN, no real account. The locator
// is stubbed read-only, the laptop request goes through the existing
// Resume testing seam, and the account is a loopback server answering
// exactly the two recovery endpoints.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/models/recovery_models.dart';
import 'package:my_cloud_app/screens/pairing_screen.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/pairing_recovery.dart';

import 'support/fake_secure_storage.dart';

const String _accountId = 'account-1';
const String _attemptId = 'attempt-1';

/// How the loopback account answers the read-only existence check.
///
/// `_attemptEnded` is the honest "no attempt is pending" answer: it is
/// what an attempt that has been cancelled or has aged out looks like
/// from the account. `_accountStatus` models an account that cannot
/// answer at all, which is NOT the same thing.
bool _attemptEnded = false;
int _accountStatus = 200;

/// Valid 64-hex pending pin (LaptopTrust.isHex(pin, 32)).
final String _pin = List<String>.filled(32, 'ab').join();

const String _laptopBase = 'https://laptop.test';

/// How often the account-side existence check has been answered. The
/// identity test asserts it is asked exactly once.
int _accountCurrentLookups = 0;

/// A laptop that never answers: the probe times out.
class _SilentLaptopClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      throw TimeoutException('the laptop did not reply in time');
}

/// A laptop that could not be reached at all: a definite failure.
class _UnreachableLaptopClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      throw const SocketException('the laptop is not listening');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer account;
  HttpOverrides? previousOverrides;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'last_signed_in_online_user_id': _accountId,
    });

    _attemptEnded = false;
    _accountStatus = 200;
    _accountCurrentLookups = 0;

    setUpSecureStorageMock();

    previousOverrides = HttpOverrides.current;

    // flutter_test answers every HttpClient with 400, which is what the
    // identity test wants (the LAN sweep fails instantly). The Resume
    // tests remove the override so a real loopback server can be the
    // account; it is restored in tearDown either way.
    account = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    account.listen((HttpRequest request) async {
      await request.drain();

      final path = request.uri.path;

      if (path == '/api/v1/recovery/attempts/current') {
        _accountCurrentLookups += 1;
        // An account that cannot answer is not an account that said
        // "nothing": no 200 means the phone must keep the normal
        // prompt rather than discard a usable draft.
        request.response..statusCode = _accountStatus;

        if (_accountStatus != 200) {
          await request.response.close();

          return;
        }

        request.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(<String, Object?>{
            'state': _attemptEnded ? 'none' : 'pending',
            if (!_attemptEnded) 'attempt_id': _attemptId,
            'expires_at': DateTime.now()
                .add(const Duration(hours: 1))
                .toUtc()
                .toIso8601String(),
          }));
      } else if (path == '/api/v1/recovery/attempts/$_attemptId/resume') {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(<String, Object?>{
            'ticket': 'resume-ticket-1',
            'expires_at': DateTime.now()
                .add(const Duration(minutes: 5))
                .toUtc()
                .toIso8601String(),
          }));
      } else {
        request.response.statusCode = 404;
      }

      await request.response.close();
    });

    ApiService.simulateColdStartForTesting();
    ApiService.resetRenewalStateForTesting();
    ApiService.setAuthStateForTesting(
      onlineToken: 'online-token-1',
      accountId: _accountId,
    );
    ApiService.setBaseUrlsForTesting(
      laptop: _laptopBase,
      online: 'http://127.0.0.1:${account.port}',
    );
    ApiService.setLocalAddressForTesting(_laptopBase);

    // The draft the interrupted pairing left on this phone: a secret,
    // a phone id and a pending pin, which is what makes it resumable.
    await PairingRecovery.ensureDraft(_accountId);
    expect(
      await PairingRecovery.savePendingPin(_accountId, _pin, _laptopBase),
      isTrue,
    );

    // No LAN sweep: the locator is stubbed and read-only, exactly like
    // production (it never calls /pair/*).
    PairingRecovery.locateForTesting =
        (String pin, String? savedAddress) async =>
            RecoveryLocation(base: _laptopBase);
  });

  tearDown(() async {
    ApiService.setResumeClientForTesting(null);
    PairingRecovery.locateForTesting = null;
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
    ApiService.setBaseUrlsForTesting();
    ApiService.setLocalAddressForTesting(null);
    HttpOverrides.global = previousOverrides;

    try {
      await account.close(force: true);
    } catch (_) {
      // Best effort: a port left open never fails the assertion.
    }
  });

  test('replacing an unfinished pairing keeps the same phone identity',
      () async {
    final before = await PairingRecovery.readDraft(_accountId);

    expect(before, isNotNull);
    expect(before!.canResume, isTrue);

    // The laptop is never found in this environment, so the start
    // fails at discovery. Reaching that point is the assertion: the
    // draft is created/kept BEFORE the sweep, which is where the old
    // code destroyed the identity.
    expect(
      await ApiService.startSecurePairing(replaceAttemptId: _attemptId),
      isFalse,
    );
    expect(ApiService.lastPairError, contains('Could not find your laptop'));

    final after = await PairingRecovery.readDraft(_accountId);

    expect(after, isNotNull);
    expect(after!.phoneId, before.phoneId);
    expect(after.secret, before.secret);
    expect(after.pendingPin, before.pendingPin);
    expect(after.pendingAddress, before.pendingAddress);
    expect(after.createdAt, before.createdAt);
    expect(after.canResume, isTrue);
  });

  test('a laptop that never answers reports an unknown outcome', () async {
    // The account copy of the interrupted attempt is reached for real
    // on loopback, so the flow reaches the laptop request.
    HttpOverrides.global = null;
    ApiService.setResumeClientForTesting(_SilentLaptopClient());

    expect(await ApiService.resumeSecurePairing(), isFalse);

    // Honest: the outcome is not known, with the two observations that
    // settle it, and no automatic repetition.
    expect(ApiService.lastPairError, contains('not known'));
    expect(ApiService.lastPairError, contains('Nothing was repeated'));
    expect(ApiService.lastPairError, isNot(contains('Could not reach your')));

    // A timeout must not strand or silently abandon the attempt the
    // account still holds: the draft is still resumable.
    expect((await PairingRecovery.readDraft(_accountId))!.canResume, isTrue);
  });

  test('an unreachable laptop still reports a failure', () async {
    HttpOverrides.global = null;
    ApiService.setResumeClientForTesting(_UnreachableLaptopClient());

    expect(await ApiService.resumeSecurePairing(), isFalse);

    // The contrast that proves the branch is chosen by exception type:
    // a definite failure is reported as one.
    expect(ApiService.lastPairError, contains('Could not reach your laptop'));
    expect(ApiService.lastPairError, isNot(contains('not known')));
  });

  // ------------------------------------------------------------
  // 3. An attempt the account no longer holds must be reported as
  //    gone, not offered as resumable. The account is the authority,
  //    so an honest "no attempt pending" both drops the draft and says
  //    so on screen; an account that cannot answer does neither.
  // ------------------------------------------------------------

  /// The pairing screen asks the account from initState, so the test
  /// waits for that real loopback round trip before asserting.
  Future<void> waitForRecoveryAnswer(WidgetTester tester) async {
    var answered = false;
    for (var i = 0; i < 20 && !answered; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();

      answered = ApiService.lastPairRecoveryExpired;
    }

    // The flag is set before the screen's setState runs, so the rebuild
    // the answer schedules can still be pending when the flag is first
    // observed. Flush it before any on-screen assertion.
    await tester.pump();
  }

  testWidgets('an ended attempt is shown as gone, with nothing to resume',
      (WidgetTester tester) async {
    expect(
      await PairingRecovery.savePendingPin(_accountId, _pin, _laptopBase),
      isTrue,
    );
    expect((await PairingRecovery.readDraft(_accountId))!.canResume, isTrue);

    _attemptEnded = true;

    HttpOverrides.global = null;

    await tester.pumpWidget(const MaterialApp(home: PairDeviceScreen()));
    await tester.pump();

    await waitForRecoveryAnswer(tester);

    expect(ApiService.lastPairRecoveryExpired, isTrue);

    // The draft for an ended attempt is dropped, so a later open cannot
    // resurrect it from secure storage.
    expect(await PairingRecovery.readDraft(_accountId), isNull);

    // Honest on screen: it says the pairing is gone for good, and it
    // offers no Resume and no Cancel for an attempt that no longer
    // exists.
    expect(
      find.text('The pairing you had halfway done is gone for good, so '
          'there is nothing to resume. Start pairing again whenever '
          'you are ready.'),
      findsOneWidget,
    );
    expect(find.text('RESUME PAIRING'), findsNothing);
    expect(find.text('Cancel pairing'), findsNothing);
    expect(find.text('Start a new pairing'), findsNothing);
    expect(find.text('START PAIRING'), findsOneWidget);

    // Read-only: the account was asked exactly once for existence.
    expect(_accountCurrentLookups, 1);

    // The fresh-start guidance still reaches the user, so nothing says
    // the pairing merely failed.
    expect(find.textContaining('Make sure j-Cloud Server is running'),
        findsOneWidget);
  });

  testWidgets('an account that cannot be asked keeps the normal prompt',
      (WidgetTester tester) async {
    expect(
      await PairingRecovery.savePendingPin(_accountId, _pin, _laptopBase),
      isTrue,
    );

    _accountStatus = 500;

    HttpOverrides.global = null;

    await tester.pumpWidget(const MaterialApp(home: PairDeviceScreen()));
    await tester.pump();

    await waitForRecoveryAnswer(tester);

    // No answer is not "no attempt": nothing is claimed about the
    // attempt, and the draft this phone holds is left resumable for
    // the next open.
    expect(ApiService.lastPairRecoveryExpired, isFalse);
    expect((await PairingRecovery.readDraft(_accountId))!.canResume, isTrue);

    expect(find.textContaining('gone for good'), findsNothing);
    expect(find.text('RESUME PAIRING'), findsNothing);
    expect(find.text('START PAIRING'), findsOneWidget);
  });
}
