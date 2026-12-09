// lib/main.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
// Flutter 3.47+ moved the Cupertino page transition out of material.dart;
// `show` keeps the import scoped to exactly one name.
import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'screens/login_screen.dart';
import 'screens/pairing_screen.dart';
import 'screens/splash_screen.dart';
import 'services/api_service.dart';
import 'theme/app_colors.dart';
import 'theme/app_tokens.dart';
import 'widgets/app_snack_bar.dart';
import 'screens/connection_screen.dart';
import 'services/connectivity_service.dart';
import 'services/laptop_trust.dart';
import 'services/notification_service.dart';
import 'services/push_notification_service.dart';
import 'services/transfer_history_store.dart';

final navigatorKey = GlobalKey<NavigatorState>();

// Lets main() show a message after swapping screens (D07b).
final scaffoldMessengerKey = GlobalKey<ScaffoldMessengerState>();

// True while the pairing screen opened by onUnauthorized is showing.
// Several laptop requests can be refused at once (files, storage,
// system info); this makes sure the screen is opened only once.
bool _pairingScreenOpen = false;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // S9: on Wi-Fi accept only the paired laptop's own certificate.
  // Must be set before ApiService.init() makes any request; init()
  // loads the saved pin.
  HttpOverrides.global = LaptopHttpOverrides();

  // The native launch screen remains visible until Flutter's first frame.
  // Keep the existing initialization in one place and let the Flutter
  // splash display while it runs.
  final initialization = _initializeServices;

  // ------------------------------------------------------------
  // D07: every caller of onUnauthorized is a LAPTOP request, and
  // ApiService has already cleared the laptop session. Signing in
  // again cannot mint a laptop session - only pairing can - so send
  // the user to pairing, not login. The online account stays signed
  // in. The pairing screen opens the app itself once pairing works.
  // If the user already chose "Not now", do not reopen it; the app's
  // pair prompt stays visible instead.
  // ------------------------------------------------------------
  ApiService.onUnauthorized = () {
    if (_pairingScreenOpen || PairDeviceScreen.dismissed) return;

    // Signed out of the account: pairing cannot work, and login is
    // already showing (D07b). Do not open pairing on top of it.
    if (!ApiService.hasOnlineToken) return;

    final navigator = navigatorKey.currentState;
    if (navigator == null) return;

    _pairingScreenOpen = true;

    navigator
        .pushAndRemoveUntil(
          MaterialPageRoute(
            builder: (_) => const PairDeviceScreen(
              reason: 'Your laptop no longer recognises this phone. '
                  'Pair again to access your files.',
            ),
          ),
          (route) => false,
        )
        .whenComplete(() => _pairingScreenOpen = false);
  };

  // ------------------------------------------------------------
  // D07b: the online service revoked this phone's sign-in
  // (refresh-token reuse, or an invalid/expired refresh token).
  // ApiService has already cleared every saved sign-in, including
  // the laptop session. Go to login and say why.
  // ------------------------------------------------------------
  ApiService.onSignedOut = () {
    PairDeviceScreen.dismissed = false;

    final navigator = navigatorKey.currentState;
    if (navigator == null) return;

    navigator.pushAndRemoveUntil(
      MaterialPageRoute(
        builder: (_) => const LoginScreen(),
      ),
      (route) => false,
    );

    final messenger = scaffoldMessengerKey.currentState;
    if (messenger != null) {
      AppSnackBar.error(
        messenger,
        'You were signed out for your security. Please sign in again.',
      );
    }
  };

  runApp(
    MyCloudApp(initialization: initialization),
  );
}

Future<void> _initializeServices() async {
  // F3: the splash UI is already on screen, so only what the FIRST
  // request needs blocks here. ApiService.init() loads tokens and the
  // saved laptop pin, so it must finish before anything touches the
  // network (Phase 2 rule from the security review). ConnectivityService
  // only starts timers/listeners and belongs to the critical path's
  // tail, not behind optional push work.
  await ApiService.init();

  // Feature 1: drop transfer history older than the retention window.
  // Best-effort, off the critical path: storage failure never blocks
  // startup and never changes the first screen.
  // One-time rewrite of the history key layout (month keys to day keys);
  // a no-op once every account has been migrated.
  unawaited(TransferHistoryStore.instance.migrateToDayKeys());
  unawaited(TransferHistoryStore.instance.pruneAllAccounts());

  ConnectivityService.instance.start();
}

// Notifications and push registration are optional features, not a
// precondition for the first screen. They are started once, right after
// the splash hands control to the connection flow, so slow plugin or
// Firebase work can never delay the user's first identity. Runtime
// validation (the backend claim, _stillCurrent, the entry-point pragma)
// is entirely unchanged: it runs on whatever message arrives whenever
// the plugin happens to be registered.
bool _deferredServicesStarted = false;

Future<void> _startDeferredServices() async {
  if (_deferredServicesStarted) return;

  _deferredServicesStarted = true;

  // Notifications are optional. Initialization never changes account/pairing.
  await NotificationService.instance.start();

  try {
    await PushNotificationService.instance
        .start()
        .timeout(const Duration(seconds: 10));
  } catch (_) {
    // Optional push initialization must not prevent file access or startup.
  }
}

class MyCloudApp extends StatelessWidget {
  const MyCloudApp({
    super.key,
    required this.initialization,
  });

  final Future<void> Function() initialization;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: navigatorKey,
      scaffoldMessengerKey: scaffoldMessengerKey,
      title: 'J-Cloud',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: AppColors.background,
        primaryColor: AppColors.accent,
        // One iOS-style push transition for the whole app (Task 2):
        // pages slide in with the Cupertino parallax while the
        // outgoing page slides slightly left. Flutter owns this
        // animation (no custom widgets, no per-route code), so every        // MaterialPageRoute gets it for free, with the built-in
        // gesture-driven pop already bound to edge swipes.
        pageTransitionsTheme: const PageTransitionsTheme(
          builders: <TargetPlatform, PageTransitionsBuilder>{
            TargetPlatform.android: CupertinoPageTransitionsBuilder(),
            TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
          },
        ),
        // One snackbar style for the whole app: floating, rounded,
        // white text. The per-call colours are the only thing a screen
        // chooses now (see AppSnackBar).
        snackBarTheme: SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
          backgroundColor: AppColors.surfaceLight,
          contentTextStyle: const TextStyle(
            color: Colors.white,
            fontSize: 14,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.md),
          ),
          elevation: 6,
          insetPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        ),
        // One dialog style for the whole app (Task 2 / Phase 5):
        // Flutter's built-in ~200 ms dialog fade stays - it is already
        // inside the AppMotion bounds - and this theme stops local
        // dialogs from re-specifying surface and radius, so every
        // confirmation in the app looks and moves the same way.
        dialogTheme: DialogThemeData(
          backgroundColor: AppColors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: AppColors.surface,
          hintStyle: const TextStyle(
            color: AppColors.textTertiary,
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide.none,
          ),
        ),
      ),
      home: SplashScreen(
        initialization: () async {
          await initialization();

          final navigator = navigatorKey.currentState;

          if (navigator == null) {
            // No UI to navigate to; still do the optional work.
            await _startDeferredServices();
            return;
          }

          await navigator.pushAndRemoveUntil(
            MaterialPageRoute<void>(
              builder: (_) => const ConnectionScreen(),
            ),
            (route) => false,
          );

          // First screen is up: optional services start behind it.
          unawaited(_startDeferredServices());
        },
      ),
    );
  }
}
