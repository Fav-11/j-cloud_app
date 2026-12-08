import 'package:flutter/material.dart';

/// Single source of truth for every colour in the app.
///
/// Nothing outside this file should construct a [Color] literal for a
/// themed surface, accent or text style. `app_tokens.dart` derives its
/// glow from [accent] rather than carrying its own copy.
class AppColors {
  AppColors._();

  // ---------------------------------------------------------------
  // SURFACES
  // ---------------------------------------------------------------

  static const Color background = Color(0xFF0D0E12);
  static const Color surface = Color(0xFF1A1C23);

  /// Raised surface (cards on top of [surface], icon tiles).
  static const Color surfaceLight = Color(0xFF252833);

  /// Interactive raised surface (secondary buttons).
  ///
  /// Deliberately the same value as [surfaceLight] today. Both names are
  /// kept because call sites mean different things by them, and merging
  /// them would lose that intent the moment the two need to diverge.
  static const Color surfaceHighlight = Color(0xFF252833);

  // ---------------------------------------------------------------
  // ACCENT
  // ---------------------------------------------------------------

  static const Color accent = Color(0xFFFFD60A);
  static const Color accentLight = Color(0xFFFFE45C);

  /// Foreground colour for content sitting ON [accent].
  ///
  /// Black, not white. White on 0xFFFFD60A measures roughly 1.7:1, far
  /// below the WCAG AA floor of 4.5:1 for body text; black measures
  /// about 12.4:1. `UpgradeDialog` already hardcoded black for exactly
  /// this reason while `GlowPrimaryButton` read this token and rendered
  /// white, so the same accent button was legible in one place and not
  /// the other.
  static const Color onAccent = Colors.black;

  // ---------------------------------------------------------------
  // TEXT
  // ---------------------------------------------------------------

  static const Color textPrimary = Color(0xFFEEEEF0);
  static const Color textSecondary = Color(0xFFA0A5B5);
  static const Color textTertiary = Color(0xFF636878);

  // ---------------------------------------------------------------
  // STATUS
  // ---------------------------------------------------------------

  static const Color success = Color(0xFF00B894);
  static const Color danger = Color(0xFFFF7675);
  static const Color warning = Color(0xFFFFB020);

  // ---------------------------------------------------------------
  // FILE TYPE COLOURS
  // ---------------------------------------------------------------
  //
  // One colour per file kind, so the same file always reads the same
  // way in the list, the grid and the details sheet. Picked to stay
  // legible on the dark [surface] background and to stay clear of the
  // yellow [accent], which is reserved for the app's own affordances.

  static const Color filePdf = Color(0xFFFF6B6B);
  static const Color fileImage = Color(0xFF4ECDC4);
  static const Color fileVideo = Color(0xFFB388FF);
  static const Color fileAudio = Color(0xFFFFB74D);
  static const Color fileArchive = Color(0xFFA1887F);
  static const Color fileDocument = Color(0xFF64B5F6);
  static const Color fileSheet = Color(0xFF81C784);
  static const Color fileSlide = Color(0xFFF06292);
  static const Color fileCode = Color(0xFF4FC3F7);
  static const Color fileGeneric = Color(0xFF9E9E9E);

  // ---------------------------------------------------------------
  // LINES
  // ---------------------------------------------------------------

  static const Color divider = Color(0xFF222530);

  // ---------------------------------------------------------------
  // AUTH
  // ---------------------------------------------------------------
  //
  // The auth screens use one decorative gradient and one orb, and these
  // are their only colours. All three are derived from the accent hue
  // (0xFFFFD60A) at low luminance, so the olive backdrop belongs to the
  // same family as the yellow affordances instead of introducing a
  // second brand colour.

  /// Top stop of the auth backdrop: the accent hue, darkened to a deep
  /// olive that still reads as "not black".
  static const Color authBackdropTop = Color(0xFF1B1C10);

  /// Bottom stop of the auth backdrop: the app background, so the
  /// gradient blends into the rest of the app at the fold.
  static const Color authBackdropBottom = background;

  /// Outer rim of the luminous orb: the darkest olive in the palette,
  /// used where the orb's radial gradient meets the panel.
  static const Color authOrbRim = Color(0xFF4A4610);

  // ---------------------------------------------------------------
  // DERIVED
  // ---------------------------------------------------------------

  /// A translucent wash of [accent], for glows and highlight fills.
  ///
  /// [opacity] is clamped so a caller cannot produce an invalid colour.
  /// Uses `withValues` rather than the deprecated `withOpacity`, which
  /// rounded through an 8-bit alpha channel and lost precision.
  static Color accentGlow(double opacity) =>
      accent.withValues(alpha: opacity.clamp(0.0, 1.0));
}
