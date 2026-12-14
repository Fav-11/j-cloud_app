// auth_screens_probe_test.dart
//
// Headless probes for the redesigned auth flow:
//   * all three screens pump at 360×800 and 1280×900 with no overflow;
//   * the panel is capped at 430 and centred on a wide surface;
//   * the links navigate between the three screens;
//   * the forgot-password flow issues a code and then swaps it for a new
//     password against a scripted server, without hitting the network;
//   * the Apple button reports unavailability instead of faking success.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/login_screen.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'support/fake_secure_storage.dart';

const String _onlineBase = 'http://online.test';

const String _resetRequestPath = '/api/v1/auth/password-reset/request';
const String _resetConfirmPath = '/api/v1/auth/password-reset/confirm';

const String _resetConstantMessage =
    'If an account exists for that email, a reset code has been sent.';

// Opaque 43-char base64url values, the shape jcloud_push_b1 and
// PushNotificationPolicy.opaque require of a registration id and guard.
final String _opaqueId = 'A' * 43;
final String _opaqueGuard = 'B' * 43;

const String _pushRegistrationKey = 'jcloud_push_registration_v1';

Future<void> _pumpAuth(
  WidgetTester tester,
  Size size, {
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  SharedPreferences.setMockInitialValues(<String, Object>{});

  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
          ),
          child: const LoginScreen(),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void _expectNoOverflow(WidgetTester tester, String screen) {
  expect(tester.takeException(), isNull, reason: '$screen overflowed');
}

/// Answers one scripted response per request and records what was sent,
/// so the reset flow is driven with no network and no server.
class _ScriptedClient extends http.BaseClient {
  _ScriptedClient();

  final List<http.Request> requests = <http.Request>[];
  final List<Object Function(http.Request)> _script =
      <Object Function(http.Request)>[];

  void respondJson(int status, Map<String, dynamic> body) {
    _script.add((_) => http.Response(
          jsonEncode(body),
          status,
          headers: <String, String>{'content-type': 'application/json'},
        ));
  }

  int callsTo(String path) =>
      requests.where((http.Request r) => r.url.path == path).length;

  Map<String, String> headersOf(String path) {
    final request = requests.lastWhere(
      (http.Request r) => r.url.path == path,
    );

    return request.headers;
  }

  Map<String, dynamic> bodyOf(String path) {
    final request = requests.lastWhere(
      (http.Request r) => r.url.path == path,
    );

    return (jsonDecode(request.body) as Map).cast<String, dynamic>();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request as http.Request);

    if (_script.isEmpty) {
      throw StateError(
        'Unexpected HTTP request ${request.method} ${request.url}',
      );
    }

    final result = _script.removeAt(0)(request);

    if (result is Exception || result is Error) throw result;

    final response = result as http.Response;

    return http.StreamedResponse(
      Stream<List<int>>.fromIterable(<List<int>>[response.bodyBytes]),
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  }
}

/// Scrolls a link into view before tapping it: at 1.3x text scale the
/// lower links sit below the fold on a 360x800 surface.
Future<void> _tapLink(WidgetTester tester, String text) async {
  final finder = find.text(text);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The keystore is a native channel; the fake keeps every test in this
  // file able to read and seed stored credentials without a device.
  setUp(setUpSecureStorageMock);

  // Empties the fake keystore so a proof seeded by an earlier test in
  // this file cannot leak into a later one.
  Future<void> resetKeystore() => const FlutterSecureStorage().deleteAll();

  testWidgets('all three screens pump at 360x800 without overflow',
      (WidgetTester tester) async {
    await _pumpAuth(tester, const Size(360, 800));

    // Sign in.
    expect(find.text('SIGN IN'), findsOneWidget);
    expect(find.text('Download Windows Server'), findsOneWidget);
    _expectNoOverflow(tester, 'Sign in @360x800');

    // Create account.
    await _tapLink(tester, "Don't have an account? Sign up");
    expect(find.text('Create Your Account?'), findsOneWidget);
    expect(find.text('REGISTER'), findsOneWidget);
    _expectNoOverflow(tester, 'Create account @360x800');

    // Back to sign in, then forgot password.
    await _tapLink(tester, 'Already have an account? Sign In');
    expect(find.text('SIGN IN'), findsOneWidget);

    await _tapLink(tester, 'Forgot Password?');
    expect(find.text('SEND CODE'), findsOneWidget);
    _expectNoOverflow(tester, 'Forgot password @360x800');
  });

  testWidgets('all three screens pump at 1280x900 without overflow',
      (WidgetTester tester) async {
    await _pumpAuth(tester, const Size(1280, 900));

    expect(find.text('SIGN IN'), findsOneWidget);
    _expectNoOverflow(tester, 'Sign in @1280x900');

    await _tapLink(tester, "Don't have an account? Sign up");
    expect(find.text('REGISTER'), findsOneWidget);
    _expectNoOverflow(tester, 'Create account @1280x900');

    await _tapLink(tester, 'Already have an account? Sign In');
    await _tapLink(tester, 'Forgot Password?');
    expect(find.text('SEND CODE'), findsOneWidget);
    _expectNoOverflow(tester, 'Forgot password @1280x900');
  });

  testWidgets('the auth panel is capped and centred on a wide surface',
      (WidgetTester tester) async {
    await _pumpAuth(tester, const Size(1280, 900));

    final panel = tester.getRect(find.byKey(const Key('auth-panel')));

    expect(panel.width, lessThanOrEqualTo(430.0));
    expect((panel.center.dx - 640.0).abs(), lessThan(1.0),
        reason: 'the panel must be horizontally centred');
  });

  testWidgets('mobile stays usable at 1.3x text scale',
      (WidgetTester tester) async {
    await _pumpAuth(tester, const Size(360, 800), textScale: 1.3);

    _expectNoOverflow(tester, 'Sign in @1.3x');

    await _tapLink(tester, "Don't have an account? Sign up");
    _expectNoOverflow(tester, 'Create account @1.3x');

    await _tapLink(tester, 'Already have an account? Sign In');
    await _tapLink(tester, 'Forgot Password?');
    _expectNoOverflow(tester, 'Forgot password @1.3x');
  });

  testWidgets('forgot password issues a code, then swaps it for a password',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final client = _ScriptedClient();
    final originalOnline = ApiService.onlineBaseUrl;

    ApiService.setBaseUrlsForTesting(online: _onlineBase);
    ApiService.setHttpClientForTesting(client);

    addTearDown(() {
      ApiService.setHttpClientForTesting(http.Client());
      ApiService.setBaseUrlsForTesting(online: originalOnline);
    });

    await _pumpAuth(tester, const Size(360, 800));

    await _tapLink(tester, 'Forgot Password?');

    await tester.enterText(
      find.byType(TextField).first,
      'owner@example.com',
    );

    // Step 1. The backend answers one constant 202 body, and the screen
    // shows exactly that sentence - never "no such account", and
    // never a claim that a mailbox received the code.
    client.respondJson(202, <String, dynamic>{
      'ok': true,
      'message': _resetConstantMessage,
    });

    await tester.tap(find.text('SEND CODE'));
    await tester.pumpAndSettle();

    expect(client.callsTo(_resetRequestPath), 1);
    expect(client.bodyOf(_resetRequestPath)['email'], 'owner@example.com');

    expect(find.text('Enter Your Code'), findsOneWidget);
    expect(find.textContaining(_resetConstantMessage), findsOneWidget);
    expect(find.text('SEND CODE'), findsNothing);

    // Step 2: the emailed code plus the new password.
    await tester.enterText(find.byType(TextField).first, '12345');
    await tester.enterText(find.byType(TextField).at(1), 'new-password-1');

    client.respondJson(200, <String, dynamic>{
      'ok': true,
      'message': 'Your password has been changed.',
    });

    await tester.tap(find.text('RESET PASSWORD'));
    await tester.pumpAndSettle();

    final confirmBody = client.bodyOf(_resetConfirmPath);

    expect(client.callsTo(_resetConfirmPath), 1);
    expect(confirmBody['email'], 'owner@example.com');
    expect(confirmBody['code'], '12345');
    expect(confirmBody['new_password'], 'new-password-1');

    // Done panel, not the form: a spent code cannot be tapped twice.
    expect(find.text('Password updated'), findsOneWidget);
    expect(
      find.textContaining('Every session on this account was signed out'),
      findsOneWidget,
    );
    expect(find.text('BACK TO SIGN IN'), findsOneWidget);
    expect(find.text('RESET PASSWORD'), findsNothing);
  });

  testWidgets('a refused reset code stays on the code step with the reason',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final client = _ScriptedClient();
    final originalOnline = ApiService.onlineBaseUrl;

    ApiService.setBaseUrlsForTesting(online: _onlineBase);
    ApiService.setHttpClientForTesting(client);

    addTearDown(() {
      ApiService.setHttpClientForTesting(http.Client());
      ApiService.setBaseUrlsForTesting(online: originalOnline);
    });

    await _pumpAuth(tester, const Size(360, 800));

    await _tapLink(tester, 'Forgot Password?');

    await tester.enterText(
      find.byType(TextField).first,
      'owner@example.com',
    );

    client.respondJson(202, <String, dynamic>{
      'ok': true,
      'message': _resetConstantMessage,
    });

    await tester.tap(find.text('SEND CODE'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '99999');
    await tester.enterText(find.byType(TextField).at(1), 'new-password-1');

    // The server's own detail is what makes a wrong code recoverable.
    client.respondJson(400, <String, dynamic>{
      'detail': 'That code is not valid. Request a new one.',
    });

    await tester.tap(find.text('RESET PASSWORD'));
    await tester.pumpAndSettle();

    expect(
      find.text('That code is not valid. Request a new one.'),
      findsOneWidget,
    );
    expect(find.text('Password updated'), findsNothing);
    expect(find.text('Enter Your Code'), findsOneWidget);
  });

  testWidgets('Apple reports that it is not available yet',
      (WidgetTester tester) async {
    await _pumpAuth(tester, const Size(360, 800));

    await tester.tap(find.text('Apple'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.textContaining("isn't available yet"), findsOneWidget);
  });

  testWidgets('an invalid reset email is refused before any request',
      (WidgetTester tester) async {
    await _pumpAuth(tester, const Size(360, 800));

    await _tapLink(tester, 'Forgot Password?');

    await tester.enterText(find.byType(TextField).first, 'not-an-email');
    await tester.tap(find.text('SEND CODE'));
    await tester.pumpAndSettle();

    expect(find.text('Enter a valid email address.'), findsOneWidget);
    expect(find.textContaining("isn't available yet"), findsNothing);
  });

  // ---------------------------------------------------------------
  // STAGE6 Option A′ (phone half): a phone that still holds this
  // account's live session proves it, and the server answers with the
  // code in the app instead of leaving it to the mailbox.
  // ---------------------------------------------------------------

  testWidgets('a signed-in phone attaches its proof and shows the in-app '
      'code', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    await resetKeystore();

    await const FlutterSecureStorage().write(
      key: 'online_auth_token',
      value: 'access-token-abc',
    );
    await const FlutterSecureStorage().write(
      key: 'phone_refresh_token',
      value: 'refresh-token-xyz',
    );
    await const FlutterSecureStorage().write(
      key: _pushRegistrationKey,
      value: jsonEncode(<String, dynamic>{
        'id': _opaqueId,
        'guard': _opaqueGuard,
        'confirmed': true,
        'base': _onlineBase,
        'owner': 7,
      }),
    );

    final client = _ScriptedClient();
    final originalOnline = ApiService.onlineBaseUrl;

    ApiService.setBaseUrlsForTesting(online: _onlineBase);
    ApiService.setHttpClientForTesting(client);

    addTearDown(() {
      ApiService.setHttpClientForTesting(http.Client());
      ApiService.setBaseUrlsForTesting(online: originalOnline);
    });

    await _pumpAuth(tester, const Size(360, 800));

    await _tapLink(tester, 'Forgot Password?');

    await tester.enterText(
      find.byType(TextField).first,
      'owner@example.com',
    );

    // The server answers with the code only because this caller proved
    // the same account's live phone session.
    client.respondJson(202, <String, dynamic>{
      'ok': true,
      'message': _resetConstantMessage,
      'reset_code': '42424',
      'expires_in': 900,
    });

    await tester.tap(find.text('SEND CODE'));
    await tester.pumpAndSettle();

    // Every half of the proof travels, and the stored access token is
    // the bearer the endpoint reads for the account match.
    final body = client.bodyOf(_resetRequestPath);
    expect(body['email'], 'owner@example.com');
    expect(body['phone_refresh_token'], 'refresh-token-xyz');
    expect(body['registration_id'], _opaqueId);
    expect(body['guard'], _opaqueGuard);
    expect(
      client.headersOf(_resetRequestPath)['authorization'],
      'Bearer access-token-abc',
    );

    // The code is filled in, and the screen says where it came from
    // instead of promising an email that may never be configured.
    expect(find.text('42424'), findsOneWidget);
    expect(find.textContaining('in this app'), findsWidgets);
    expect(find.textContaining('from your email'), findsNothing);
  });

  testWidgets('a reset request with no stored proof carries only the email',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    await resetKeystore();

    final client = _ScriptedClient();
    final originalOnline = ApiService.onlineBaseUrl;

    ApiService.setBaseUrlsForTesting(online: _onlineBase);
    ApiService.setHttpClientForTesting(client);

    addTearDown(() {
      ApiService.setHttpClientForTesting(http.Client());
      ApiService.setBaseUrlsForTesting(online: originalOnline);
    });

    await _pumpAuth(tester, const Size(360, 800));

    await _tapLink(tester, 'Forgot Password?');

    await tester.enterText(
      find.byType(TextField).first,
      'owner@example.com',
    );

    client.respondJson(202, <String, dynamic>{
      'ok': true,
      'message': _resetConstantMessage,
    });

    await tester.tap(find.text('SEND CODE'));
    await tester.pumpAndSettle();

    // Signed out: nothing to prove, so nothing is claimed. The proof
    // fields and the bearer are both absent, and the request stays
    // exactly the unauthenticated one the endpoint was built for.
    final headers = client.headersOf(_resetRequestPath);
    expect(headers.containsKey('authorization'), isFalse);
    expect(client.bodyOf(_resetRequestPath).keys.toSet(), <String>{'email'});

    // The email copy is untouched for this caller.
    expect(find.textContaining('from your email'), findsOneWidget);
    expect(find.textContaining('in this app'), findsNothing);
  });
}
