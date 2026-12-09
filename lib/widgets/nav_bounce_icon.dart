// lib/widgets/nav_bounce_icon.dart
//
// Bottom-nav selection feedback (AppMotion).
//
// A single small overshoot-and-settle on the icon the moment its tab
// becomes active: the icon pops to ~1.08x and settles back inside
// ~260 ms (AppMotion.settleScale - one damped half-cycle, no spring
// physics, physically incapable of repeated bouncing).
//
// The widget is render-transparent: the Icon inside inherits its
// colour and size from the surrounding IconTheme, so the root shell's
// capsule bar (or any other bar) owns the colours and this widget
// owns only the motion. Nothing animates when a tab is merely
// visited once and the state does not flip to THIS tab.

import 'package:flutter/material.dart';

import '../theme/app_motion.dart';

class NavBounceIcon extends StatefulWidget {
  const NavBounceIcon({super.key, required this.icon, required this.selected});

  final IconData icon;
  final bool selected;

  @override
  State<NavBounceIcon> createState() => _NavBounceIconState();
}

class _NavBounceIconState extends State<NavBounceIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: AppMotion.medium,
  );

  @override
  void didUpdateWidget(NavBounceIcon oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (!oldWidget.selected && widget.selected) {
      if (AppMotion.disabledIn(context)) {
        _controller.value = 0.0; // motion off: stay at rest on selection
      } else {
        _controller.forward(from: 0.0);
      }
    } else if (oldWidget.selected && !widget.selected) {
      _controller.value = 0.0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final scale = AppMotion.settleScale(_controller.value);

        return Transform.scale(
          scale: scale,
          child: Icon(widget.icon),
        );
      },
    );
  }
}
