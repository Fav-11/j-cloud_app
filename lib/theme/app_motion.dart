// lib/theme/app_motion.dart
//
// The app's single motion language (Task 2). Every animated surface in
// the app reads its durations, curves and stagger timing from here, so
// arbitrary `Duration(milliseconds: …)` and curve literals stop
// scattering across screens.
//
// Design constraints (PERFORMANCE_REVIEW, Task 2, Redmi 14C baseline):
//
//  * Flutter-native only. No animation package: every controller here
//    costs one timeline entry and a small State object, not a
//    dependency.
//  * Short and purposeful. Nothing here runs longer than ~420 ms, and
//    nothing decorative loops forever; loading spinners already delay
//    themselves via `DelayedSpinner`.
//  * Transform/opacity only. Every widget built on these tokens MUST
//    animate a transform or an opacity - never a layout, a shadow or a
//    blur - so the rasteriser stays cheap on low-end GPUs.
//
// Reduced motion: `disabledIn(context)` reads the OS-level setting
// (`MediaQuery.maybeDisableAnimationsOf` - Android's "remove
// animations" / iOS Reduce Motion). Each motion widget short-circuits
// to its end state when it is true; static status text and progress
// bars always remain, so animation never replaces status information.

import 'dart:math' as math;

import 'package:flutter/material.dart';

class AppMotion {
  AppMotion._();

  // ---------------------------------------------------------------
  // DURATIONS
  // ---------------------------------------------------------------

  /// Micro feedback: press scale, icon settle. Short enough to stay
  /// responsive under rapid tapping.
  static const Duration fast = Duration(milliseconds: 130);

  /// Entrances and small content swaps (list rows, empty states).
  static const Duration normal = Duration(milliseconds: 240);

  /// Larger surfaces appearing (a details sheet settling, an options
  /// block appearing on first build).
  static const Duration medium = Duration(milliseconds: 300);

  /// Longest deliberate motion in the app.
  static const Duration slow = Duration(milliseconds: 420);

  // ---------------------------------------------------------------
  // CURVES
  // ---------------------------------------------------------------

  /// Elements ARRIVING: fast start, gentle landing (the iOS
  /// decelerate feel). Default for entrances and sheets.
  static const Curve arrive = Curves.easeOutCubic;

  /// Elements LEAVING: calm start, quick exit.
  static const Curve leave = Curves.easeInCubic;

  /// Press feedback: in fast, out soft.
  static const Curve pressIn = Curves.easeOut;
  static const Curve pressOut = Curves.easeOutCubic;

  // ---------------------------------------------------------------
  // STAGGER
  // ---------------------------------------------------------------

  /// Delay between consecutive list items entering. Capped after
  /// `[maxStaggerDepth]` items: everything deeper enters with the
  /// same last delay, so a 2,000-file list never queues a 30 s
  /// cascade and scrolling adds no waiting.
  static const Duration staggerStep = Duration(milliseconds: 36);
  static const int maxStaggerDepth = 8;

  /// The entrance delay for zero-based list position [index].
  static Duration stagger(int index) {
    if (index <= 0) return Duration.zero;
    final depth = index < maxStaggerDepth ? index : maxStaggerDepth;
    return staggerStep * depth;
  }

  // ---------------------------------------------------------------
  // SPRING-LIKE SETTLE
  // ---------------------------------------------------------------

  /// A single, SMALL overshoot-and-settle, used for the bottom-nav
  /// icon select. One damped half-cycle of a sine: cheaper than
  /// integrating a [SpringSimulation], and physically incapable of
  /// the continuous bouncing the task forbids.
  ///
  /// [t] runs 0..1; the returned scale runs 1.0 → ~1.08 → 1.0.
  static double settleScale(double t) {
    if (t <= 0) return 1.0;
    if (t >= 1) return 1.0;
    // Sine half-cycle through the interval; peak lands near t≈0.55,
    // amplitude keeps the pop inside "premium and subtle" bounds.
    final shaped = math.sin(math.pi * math.pow(t, 0.7));
    return 1.0 + 0.08 * shaped;
  }

  // ---------------------------------------------------------------
  // REDUCED MOTION
  // ---------------------------------------------------------------

  /// True when the OS asks for reduced animation. Motion widgets call
  /// this once and either skip or jump to their end state.
  ///
  /// `maybeDisableAnimationsOf` returns null before MediaQuery exists;
  /// treating null as "animations allowed" keeps tooling/tests simple.
  static bool disabledIn(BuildContext context) {
    return MediaQuery.maybeDisableAnimationsOf(context) ?? false;
  }
}
