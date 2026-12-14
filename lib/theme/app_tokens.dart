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

/// Total height of the floating bottom navigation capsule.
///
/// Used as extra bottom padding on scrollable content so the last
/// item is not obscured by the capsule when scrolled to the end.
///
/// Re-measured from `_FloatingNavCapsule` in `root_shell.dart`, whose
/// items carry an icon above a visible label:
/// SafeArea bottom (nominal 12) + bar padding 4 top / 8 bottom (12) +
/// capsule border 1*2 (2) + capsule padding 6*2 (12) + item ring and
/// gap 2+2 on both sides (8) + pill padding 6*2 (12) + icon 22 +
/// gap 3 + label line 11*1.2 (13.2) ≈ 96dp.
class AppTokens {
  AppTokens._();
  static const double floatingCapsuleHeight = 96.0;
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

  /// [base] with every layer's alpha multiplied by [t] (0..1).
  ///
  /// Use this instead of wrapping a shadowed box in an Opacity /
  /// FadeTransition: Impeller (the Android renderer) refuses inherited
  /// opacity on shadow-drawing entities, and each animated frame logs
  /// "SetInheritedOpacity should never be called". A fading shadow must
  /// therefore fade its own alpha. Geometry is copied verbatim, so the
  /// glow looks identical - only its strength animates.
  ///
  /// Written after the two animated shadows in the app (the nav halo in
  /// root_shell.dart and the FloatingSnackbar box) were caught emitting
  /// that error on a Redmi device.
  static List<BoxShadow> scaled(List<BoxShadow> base, double t) {
    if (t == 1.0) return base;
    return List.unmodifiable([
      for (final BoxShadow shadow in base)
        BoxShadow(
          color: shadow.color.withValues(alpha: shadow.color.a * t),
          blurRadius: shadow.blurRadius,
          spreadRadius: shadow.spreadRadius,
          offset: shadow.offset,
          blurStyle: shadow.blurStyle,
        ),
    ]);
  }
}
