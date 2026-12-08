// auth_screens_probe_test.dart
//
// Headless probes for the redesigned auth flow:
//   * all three screens pump at 360×800 and 1280×900 with no overflow;
//   * the panel is capped at 430 and centred on a wide surface;
//   * the links navigate between the three screens;
//   * the forgot-password answer is the honest "not available" panel;
//   * the Apple button reports unavailability instead of faking success.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/login_screen.dart';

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

  testWidgets('forgot password answers honestly and points at Google',
      (WidgetTester tester) async {
    await _pumpAuth(tester, const Size(360, 800));

    await _tapLink(tester, 'Forgot Password?');

    await tester.enterText(find.byType(TextField).first, 'owner@example.com');
    await tester.tap(find.text('SEND CODE'));
    await tester.pumpAndSettle();

    // Title and service message both say it is not available.
    expect(find.textContaining("isn't available yet"), findsWidgets);
    expect(find.textContaining('Continue with Google'), findsOneWidget);
    // Nothing claims a code was sent; the panel says none was.
    expect(find.textContaining('No email was sent'), findsOneWidget);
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
}
