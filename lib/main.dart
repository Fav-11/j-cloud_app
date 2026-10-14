// lib/main.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'screens/login_screen.dart';
import 'screens/pairing_screen.dart';
import 'services/api_service.dart';
import 'theme/app_colors.dart';
import 'screens/connection_screen.dart';
import 'services/connectivity_service.dart';
import 'services/laptop_trust.dart';
import 'services/notification_service.dart';
import 'services/push_notification_service.dart';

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

  await ApiService.init();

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

    scaffoldMessengerKey.currentState?.showSnackBar(
      const SnackBar(
        content: Text(
          'You were signed out for your security. Please sign in again.',
        ),
      ),
    );
  };

  // Notifications are optional. Initialization never changes account/pairing.
  await NotificationService.instance.start();
  try {
    await PushNotificationService.instance.start()
        .timeout(const Duration(seconds: 10));
  } catch (_) {
    // Optional push initialization must not prevent file access or startup.
  }
  ConnectivityService.instance.start();
  runApp(
    const MyCloudApp(),
  );
}

class MyCloudApp extends StatelessWidget {
  const MyCloudApp({
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: navigatorKey,
      scaffoldMessengerKey: scaffoldMessengerKey,
      title: 'My Cloud',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: AppColors.background,
        primaryColor: AppColors.accent,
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
      home: const ConnectionScreen(),
    );
  }
}
