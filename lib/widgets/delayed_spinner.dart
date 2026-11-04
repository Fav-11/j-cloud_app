// lib/widgets/delayed_spinner.dart
//
// F9: shared loading spinner with a delay and a fade.
//
// Most loads finish in well under a second; a spinner that flashes on
// screen for 150 ms reads as flicker, and swapping skeleton/filler
// content out from under the user with no fade reads as a jump. This
// widget shows nothing for the first `showAfter`, then fades in once —
// and if the widget is replaced by real content meanwhile (its usual
// fate), the fade and any pending timer are simply disposed.

import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

class DelayedSpinner extends StatefulWidget {
  const DelayedSpinner({
    super.key,
    this.showAfter = const Duration(milliseconds: 250),
    this.size = 28,
  });

  /// How long content must be missing before the spinner appears at
  /// all. Under ~2 frames of load, nothing is rendered at all.
  final Duration showAfter;

  final double size;

  @override
  State<DelayedSpinner> createState() => _DelayedSpinnerState();
}

class _DelayedSpinnerState extends State<DelayedSpinner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _fade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 150),
  );
  Timer? _delay;

  @override
  void initState() {
    super.initState();
    _delay = Timer(widget.showAfter, () {
      if (mounted) _fade.forward();
    });
  }

  @override
  void dispose() {
    _delay?.cancel();
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _fade,
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: const CircularProgressIndicator(
          color: AppColors.accent,
          strokeWidth: 3,
        ),
      ),
    );
  }
}
