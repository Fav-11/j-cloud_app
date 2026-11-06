// lib/widgets/pressable_scale.dart
//
// Press feedback in the app's motion language (AppMotion).
//
// Apple surfaces respond to touch with a small compress, not a ripple
// alone. This widget applies that compress (scale 0.97) using ONLY
// scale - no elevation, shadow or blur - and returns the child to
// rest within a hundred milliseconds of release.
//
// SAFETY: the wrapper is deliberately NOT a GestureDetector. It uses a
// raw `Listener` for pointer events, so it never joins the gesture
// arena: widgets inside it (InkWell, buttons, ListTile) keep sole
// ownership of taps and cannot double-fire. Any widget with its own
// tap handling can be wrapped without changing behaviour.
//
// A press that turns into a scroll cancels itself after 12 px of
// movement, so a row never stays compressed under an active drag.

import 'package:flutter/material.dart';

import '../theme/app_motion.dart';

class PressableScale extends StatefulWidget {
  const PressableScale({
    super.key,
    required this.child,
    this.pressedScale = 0.97,
    this.enabled = true,
  });

  final Widget child;

  /// Scale while a pointer is down on the child. 0.97 reads clearly
  /// without looking squashed.
  final double pressedScale;

  /// When false (e.g. reduced motion), the child passes through with
  /// no listeners attached at all.
  final bool enabled;

  @override
  State<PressableScale> createState() => _PressableScaleState();
}

class _PressableScaleState extends State<PressableScale> {
  bool _down = false;

  /// Where the current press started. Raw pointer coordinates only -
  /// no gesture recognisers are involved.
  Offset? _pressOrigin;

  /// Movement beyond this and the press is cancelled: the finger has
  /// started a scroll.
  static const double _slopDistance = 12.0;

  void _setDown(bool down) {
    // A press can outlive the widget: rows scroll or screens navigate
    // while the finger is still down, and the released pointer events
    // then arrive on a disposed State. Never setState after dispose.
    if (!mounted) return;
    if (_down != down) {
      setState(() => _down = down);
    }
  }

  void _onPointerDown(PointerDownEvent event) {
    _pressOrigin = event.position;
    _setDown(true);
  }

  void _onPointerUp(PointerEvent event) {
    _pressOrigin = null;
    _setDown(false);
  }

  void _onPointerCancel(PointerEvent event) {
    _pressOrigin = null;
    _setDown(false);
  }

  void _onPointerMove(PointerMoveEvent event) {
    final origin = _pressOrigin;

    if (origin == null || !_down) return;

    if ((event.position - origin).distance > _slopDistance) {
      _pressOrigin = null;
      _setDown(false);
    }
  }

  @override
  void dispose() {
    // Drop the press bookkeeping so a late pointer event has nothing
    // stale to consult.
    _pressOrigin = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;

    // AnimatedScale diff-checks the target value: holding the pointer
    // down costs nothing, and release is a single 130 ms tween.
    return Listener(
      onPointerDown: _onPointerDown,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      onPointerMove: _onPointerMove,
      child: AnimatedScale(
        scale: _down ? widget.pressedScale : 1.0,
        duration: AppMotion.fast,
        curve: _down ? AppMotion.pressIn : AppMotion.pressOut,
        child: widget.child,
      ),
    );
  }
}
