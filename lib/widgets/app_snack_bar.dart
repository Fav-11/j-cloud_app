// lib/widgets/app_snack_bar.dart
//
// One way to show a snackbar in this app.
//
// Before this file every screen built its own `SnackBar` and set its
// own colours: some used `Colors.red`, some `AppColors.danger`, some
// `AppColors.surface`, and the text colour was left to the default in
// most of them. The result was a different snackbar in every screen.
//
// The global `SnackBarThemeData` in main.dart now decides the shape
// (floating, rounded), the elevation and the text colour. This helper
// adds the three things a caller actually wants to say: success,
// error, or just information.

import 'package:flutter/material.dart';

import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';

/// Shows a snackbar in the app's one style.
class AppSnackBar {
  AppSnackBar._();

  /// An ordinary message.
  ///
  /// Uses the app's surface colour, so it reads as information rather
  /// than as a problem.
  static void show(
    ScaffoldMessengerState messenger,
    String message, {
    Duration? duration,
    SnackBarAction? action,
  }) {
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: AppColors.surfaceLight,
        duration: duration ?? const Duration(seconds: 4),
        action: action,
      ),
    );
  }

  /// Something worked.
  static void success(
    ScaffoldMessengerState messenger,
    String message, {
    Duration? duration,
  }) {
    messenger.showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const Icon(
              Icons.check_circle_outline,
              color: Colors.white,
              size: 20,
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(child: Text(message)),
          ],
        ),
        backgroundColor: const Color.fromARGB(255, 8, 124, 101),
        duration: duration ?? const Duration(seconds: 4),
      ),
    );
  }

  /// Something went wrong.
  ///
  /// Red with white text: the one snackbar the user must not be able
  /// to read past.
  static void error(
    ScaffoldMessengerState messenger,
    String message, {
    Duration? duration,
    SnackBarAction? action,
  }) {
    messenger.showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const Icon(
              Icons.error_outline,
              color: Colors.white,
              size: 20,
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(child: Text(message)),
          ],
        ),
        backgroundColor: const Color.fromARGB(255, 133, 6, 6),
        duration: duration ?? const Duration(seconds: 5),
        action: action,
      ),
    );
  }
}
