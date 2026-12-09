// lib/widgets/floating_snackbar.dart
//
// Persistent floating snackbar (FLOATING_SNACKBAR_DESIGN.md).
//
// The app's temporary messages live in `AppSnackBar`, which uses the
// ScaffoldMessenger: it auto-dismisses after a few seconds, sits at the
// bottom, and disappears whenever the route below it changes. None of
// that fits a status the user must keep seeing - laptop offline, online
// service unreachable, unfinished pairing. This widget is the anchored
// counterpart: it stays until the user closes it.
//
// Everything visual comes from the theme tokens, so it moves with the
// rest of the app:
//   * background  - the existing error-snackbar red (app_snack_bar.dart)
//   * border/glow - firebrick via AppGlow.of
//   * radius      - AppRadius.xl (24dp capsule)
//   * motion      - 200ms slide-down in (AppMotion.normal + arrive),
//                   100ms slide-up out (AppMotion.fast + leave), and a
//                   straight jump to the end state when the OS asks for
//                   reduced motion (AppMotion.disabledIn)
//
// Motion respects the PERFORMANCE_REVIEW rules (Redmi 14C baseline): the
// slide is a transform, and the fade moves each paint's alpha instead of
// blurring or relaying out, so nothing here triggers a relayout on a
// low-end GPU.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/app_colors.dart';
import '../theme/app_motion.dart';
import '../theme/app_tokens.dart';

class FloatingSnackbar extends StatefulWidget {
  const FloatingSnackbar({
    super.key,
    required this.title,
    required this.message,
    required this.icon,
    this.actionLabel,
    this.onAction,
    required this.onDismiss,
    this.backgroundColor = const Color.fromARGB(255, 133, 6, 6),
    this.borderColor = const Color(0xFFB22222),
    this.iconColor = AppColors.danger,
    this.addStatusBarInset = true,
  });

  /// Headline, kept to one line where possible.
  final String title;

  /// Supporting line. Explains what the state means, not what button
  /// does.
  final String message;

  /// Leading glyph. Callers pass the icon that names the state (wifiOff,
  /// cloudOff, laptop); alertTriangle is the generic warning.
  final IconData icon;

  /// Optional trailing action (Pair Now / Try Again). Null renders no
  /// button, which is what the laptop-offline banner needs.
  final String? actionLabel;

  /// Called when the action button is tapped. Ignored when null.
  final VoidCallback? onAction;

  /// Called once the exit animation (or the reduced-motion jump) has
  /// finished, so the parent can drop this widget from the tree.
  final VoidCallback onDismiss;

  final Color backgroundColor;
  final Color borderColor;
  final Color iconColor;

  /// Whether the top margin includes the system status-bar inset.
  ///
  /// Default true: the snackbar can be placed anywhere and still clear
  /// the status bar. [RootShell] already puts it inside a SafeArea, so it
  /// passes false - the inset is consumed once, not twice.
  final bool addStatusBarInset;

  @override
  State<FloatingSnackbar> createState() => _FloatingSnackbarState();
}

class _FloatingSnackbarState extends State<FloatingSnackbar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final CurvedAnimation _animation;

  /// True once the OS preference has been read. Null means "not read
  /// yet": the first `didChangeDependencies` compares against null and
  /// always runs its branch, so a normal device starts its enter
  /// animation on the very first frame. Defaulting this to `false`
  /// instead made that first call look like "nothing changed" and
  /// `forward()` never ran, which left the snackbar at animation value
  /// 0 - every colour, border, glow and text alpha multiplied by zero,
  /// and the SlideTransition parked one full height above its own box.
  /// The widget still occupied its layout height, so it silently
  /// reserved a blank band at the top of the shell.
  bool? _reducedMotion;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: AppMotion.normal,
      // Enter from fully hidden: the first build is the top of the
      // slide-down, not the end state.
      value: 0,
    );
    _animation = CurvedAnimation(
      parent: _controller,
      // Arrive slides down (fast start, gentle landing).
      curve: AppMotion.arrive,
      // Leaving slides back up with its own curve.
      reverseCurve: AppMotion.leave,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = AppMotion.disabledIn(context);
    // `_reducedMotion` is null on the first call, so this is never
    // treated as "unchanged": the enter always starts here.
    if (reduced == _reducedMotion) return;
    _reducedMotion = reduced;

    if (reduced) {
      // Reduced motion: no controller run at all, render the end state.
      _controller.stop();
      _controller.value = 1;
      return;
    }

    _controller.duration = AppMotion.normal;
    _controller.forward();
  }

  @override
  void dispose() {
    _animation.dispose();
    _controller.dispose();
    super.dispose();
  }

  /// Runs the exit, then tells the parent to unmount this widget. Under
  /// reduced motion the exit is immediate.
  void _dismiss() {
    widget.onDismiss();
  }

  void _close() {
    if (!mounted) return;
    if (_reducedMotion == true) {
      _dismiss();
      return;
    }

    _controller.duration = AppMotion.fast;
    _controller.reverse().whenComplete(() {
      if (mounted) _dismiss();
    });
  }

  @override
  Widget build(BuildContext context) {
    final topInset =
        widget.addStatusBarInset ? MediaQuery.paddingOf(context).top : 0.0;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.lg + topInset,
        AppSpacing.lg,
        0,
      ),
      child: SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(0, -1),
          end: Offset.zero,
        ).animate(_animation),
        // Fade by animating this box's own paint alpha, not by wrapping
        // it in a layer Opacity: Impeller (the Android renderer)
        // refuses inherited opacity on the shadow entities a
        // boxShadow paints, logging SetInheritedOpacity errors on every
        // animated frame. The row's content still rides an inner
        // Opacity - plain text and icons accept opacity fine - so the
        // fade looks exactly as before.
        child: AnimatedBuilder(
          animation: _animation,
          builder: (context, child) {
            final double t = _animation.value;
            return Container(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.lg,
                vertical: AppSpacing.md,
              ),
              decoration: BoxDecoration(
                color: widget.backgroundColor.withValues(
                  alpha: widget.backgroundColor.a * t,
                ),
                borderRadius: BorderRadius.circular(AppRadius.xl),
                border: Border.all(
                  color: widget.borderColor.withValues(
                    alpha: widget.borderColor.a * t,
                  ),
                  width: 1,
                ),
                boxShadow: <BoxShadow>[
                  ...AppGlow.scaled(
                    AppGlow.of(widget.borderColor, alpha: 0.3),
                    t,
                  ),
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.35 * t),
                    blurRadius: 20,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: t >= 1.0 ? child! : Opacity(opacity: t, child: child),
            );
          },
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(widget.icon, color: widget.iconColor, size: 20),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.title,
                      style: const TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      widget.message,
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                        height: 1.3,
                      ),
                    ),
                  ],
                ),
              ),
              if (widget.actionLabel != null && widget.onAction != null)
                TextButton(
                  onPressed: widget.onAction,
                  child: Text(
                    widget.actionLabel!,
                    style: const TextStyle(
                      color: AppColors.accent,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              SizedBox(
                width: 40,
                height: 40,
                child: IconButton(
                  tooltip: 'Dismiss',
                  padding: EdgeInsets.zero,
                  icon: const Icon(
                    LucideIcons.x,
                    color: AppColors.textTertiary,
                    size: 18,
                  ),
                  onPressed: _close,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
