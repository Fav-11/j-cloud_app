// lib/widgets/entrance_item.dart
//
// Staggered entrance in the app's motion language (AppMotion).
//
// Wrap a list item with this and it fades in while translating up a
// few pixels, delayed by [AppMotion.stagger] for its index - the
// iOS-style one-two-three arrival for the first screenful of results.
//
// Cost notes (Redmi 14C baseline):
//
//  * Lazy lists only: the animation exists per BUILT item, so with
//    ListView.builder/SliverList no offscreen row ever animates.
//  * Transform + opacity only; no shadows, no layout animation.
//  * Each item animates ONCE per mount. Re-sorting or re-searching
//    reorders rows without replaying the cascade (a repeated cascade
//    on every keystroke is exactly the "constant motion" the task
//    forbids).
//  * The child is cached outside the rebuilt subtree, so during the
//    animation only the opacity layer re-lays its paint clip.

import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/app_motion.dart';

class EntranceItem extends StatefulWidget {
  const EntranceItem({super.key, required this.index, required this.child});

  /// Zero-based position in the list. Drives the stagger delay, capped
  /// by [AppMotion.maxStaggerDepth].
  final int index;

  final Widget child;

  @override
  State<EntranceItem> createState() => _EntranceItemState();
}

class _EntranceItemState extends State<EntranceItem>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: AppMotion.normal,
  );

  late final CurvedAnimation _t = CurvedAnimation(
    parent: _controller,
    curve: AppMotion.arrive,
  );

  bool _started = false;

  Timer? _delayTimer;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();

    if (_started) return;
    _started = true;

    // First dependency resolution is the earliest safe point to read
    // the reduced-motion setting (MediaQuery may not exist in
    // initState).
    if (AppMotion.disabledIn(context)) {
      _controller.value = 1.0;
      return;
    }

    _delayTimer = Timer(AppMotion.stagger(widget.index), () {
      if (mounted) _controller.forward();
    });
  }

  @override
  void didUpdateWidget(EntranceItem oldWidget) {
    super.didUpdateWidget(oldWidget);

    // Index changes (re-sort, search) never replay the cascade. The
    // one-shot rule from the class comment keeps scrolling state and
    // list churn free of repeated motion.
    if (_started && oldWidget.index != widget.index) {
      _delayTimer?.cancel();
    }
  }

  @override
  void dispose() {
    _delayTimer?.cancel();
    _t.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final child = widget.child;

    // Fully settled: the cheap case. No opacity layer, no transform,
    // just the child as it was before.
    if (_controller.isCompleted) return child;

    return FadeTransition(
      opacity: _t,
      child: AnimatedBuilder(
        animation: _t,
        child: child,
        builder: (context, cachedChild) {
          return Transform.translate(
            offset: Offset(0, 10.0 * (1.0 - _t.value)),
            child: cachedChild,
          );
        },
      ),
    );
  }
}
