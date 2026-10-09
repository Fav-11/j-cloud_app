import 'package:flutter/material.dart';
import 'app_colors.dart';

/// Spacing scale. Unchanged - every value here is already in use.
class AppSpacing {
  static const double xs = 4.0;
  static const double sm = 8.0;
  static const double md = 12.0;
  static const double lg = 16.0;
  static const double xl = 20.0;
  static const double xxl = 24.0;
  static const double xxxl = 32.0;
}

// Corner-radius scale. Unchanged.
class AppRadius {
  static const double sm = 8.0;
  static const double md = 12.0;
  static const double lg = 16.0;
  static const double xl = 24.0;
  static const double full = 999.0;
}

/// Elevation glows.
///
/// FIXED (D41): these previously hardcoded 0xFF6C5CE7 - a purple left over
/// from the pre-yellow theme. Every primary button therefore rendered a
/// purple halo around a yellow face. The glow now derives from
/// AppColors.accent, so the theme has exactly one source of truth for the
/// accent colour and changing it updates the glow automatically.
///
/// FIXED (D41, part 2): `soft` and `strong` were mutable `static List`,
/// so any caller could reassign or mutate the shared shadow list at
/// runtime. They are now unmodifiable.
///
/// FIXED (D30-family): `withOpacity` is deprecated. Replaced with
/// `withValues(alpha:)`, which is precision-preserving. This requires
/// Flutter 3.27+; pubspec.lock already pins flutter >=3.44.0.
class AppGlow {
  AppGlow._();

  static final List<BoxShadow> soft = List.unmodifiable([
    BoxShadow(
      color: AppColors.accent.withValues(alpha: 0.15),
      blurRadius: 16,
      spreadRadius: 2,
    ),
  ]);
  static final List<BoxShadow> strong = List.unmodifiable([
    BoxShadow(
      color: AppColors.accent.withValues(alpha: 0.35),
      blurRadius: 24,
      spreadRadius: 4,
    ),
  ]);

  /// Glow in an arbitrary colour - use for danger/success affordances so
  /// they do not have to hand-roll a BoxShadow.
  static List<BoxShadow> of(Color color, {double alpha = 0.15}) {
    return List.unmodifiable([
      BoxShadow(
        color: color.withValues(alpha: alpha),
        blurRadius: 16,
        spreadRadius: 2,
      ),
    ]);
  }
}
