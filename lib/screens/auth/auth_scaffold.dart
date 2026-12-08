// lib/screens/auth/auth_scaffold.dart
//
// The shared shell for the three auth screens (sign in, create account,
// forgot password). It owns the one decorative background (a deep-olive
// two-stop gradient), the luminous orb, and the local input theme, so
// the three screens differ only in their content.
//
// Layout contract (same as connection_screen.dart, Package D defect 3):
// SafeArea -> LayoutBuilder -> SingleChildScrollView ->
// ConstrainedBox(minHeight) -> Center -> panel (maxWidth 430). A bare
// Center inside a scroll view receives unbounded height and silently
// top-aligns, and a fixed-height column overflows in landscape. This
// arrangement centres on wide screens and scrolls when the keyboard or
// text scaling needs more room.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../theme/app_colors.dart';
import '../../theme/app_tokens.dart';
import '../../widgets/brand_icon.dart';
import '../../widgets/entrance_item.dart';
import '../../widgets/pressable_scale.dart';

/// The panel width above which the auth card stops growing.
const double _authPanelMaxWidth = 430;

class AuthScaffold extends StatelessWidget {
  const AuthScaffold({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      // The gradient is the only backdrop decoration. It is a two-stop
      // wash from deep olive into the app background, so the auth screens
      // blend into the rest of the app at the fold.
      body: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              AppColors.authBackdropTop,
              AppColors.authBackdropBottom,
            ],
          ),
        ),
        child: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) => SingleChildScrollView(
              keyboardDismissBehavior:
                  ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.xxl,
                vertical: AppSpacing.xxxl,
              ),
              child: ConstrainedBox(
                constraints:
                    BoxConstraints(minHeight: constraints.maxHeight),
                child: Center(
                  child: ConstrainedBox(
                    key: const Key('auth-panel'),
                    constraints: const BoxConstraints(
                      maxWidth: _authPanelMaxWidth,
                    ),
                    child: EntranceItem(index: 0, child: child),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A small luminous orb: the one decorative element on the auth screens.
///
/// 52 dp, inside the requested 40–56 dp range, with a radial gradient
/// from [AppColors.accentLight] through [AppColors.accent] to
/// [AppColors.authOrbRim] and the app's ambient glow. Purely decorative,
/// so it is excluded from semantics.
class AuthOrb extends StatelessWidget {
  const AuthOrb({super.key, this.size = 52});

  final double size;

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: const RadialGradient(
            center: Alignment(-0.3, -0.35),
            colors: [
              AppColors.accentLight,
              AppColors.accent,
              AppColors.authOrbRim,
            ],
            stops: [0.0, 0.55, 1.0],
          ),
          boxShadow: AppGlow.strong,
        ),
      ),
    );
  }
}

/// The auth screens' local theme: input fields sit on [AppColors.surfaceLight]
/// with thin divider-coloured borders, and focus switches the border to
/// the accent. Applied through a local [Theme] so main.dart's global
/// theme is untouched.
class AuthTheme extends StatelessWidget {
  const AuthTheme({super.key, required this.child});

  final Widget child;

  static OutlineInputBorder _border(Color color, {double width = 1.0}) =>
      OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: BorderSide(color: color, width: width),
      );

  @override
  Widget build(BuildContext context) {
    return Theme(
      data: Theme.of(context).copyWith(
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: AppColors.surfaceLight,
          prefixIconColor: AppColors.textSecondary,
          suffixIconColor: AppColors.textSecondary,
          labelStyle: const TextStyle(color: AppColors.textSecondary),
          hintStyle: const TextStyle(color: AppColors.textTertiary),
          errorStyle: const TextStyle(color: AppColors.danger),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.lg,
            vertical: AppSpacing.lg,
          ),
          border: _border(AppColors.divider),
          enabledBorder: _border(AppColors.divider),
          focusedBorder: _border(AppColors.accent, width: 1.4),
          errorBorder: _border(AppColors.danger),
          focusedErrorBorder: _border(AppColors.danger, width: 1.4),
        ),
        textSelectionTheme: TextSelectionThemeData(
          cursorColor: AppColors.accent,
          selectionColor: AppColors.accentGlow(0.25),
          selectionHandleColor: AppColors.accent,
        ),
        checkboxTheme: CheckboxThemeData(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.sm),
          ),
          side: const BorderSide(color: AppColors.divider, width: 1.4),
          fillColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.selected)
                ? AppColors.accent
                : AppColors.accentGlow(0),
          ),
          checkColor: const WidgetStatePropertyAll(AppColors.onAccent),
        ),
      ),
      child: child,
    );
  }
}

/// One labelled auth text field, in the app's one field style.
class AuthTextField extends StatelessWidget {
  const AuthTextField({
    super.key,
    required this.controller,
    required this.label,
    this.hint,
    this.icon,
    this.obscure = false,
    this.suffixIcon,
    this.keyboardType,
    this.textInputAction,
    this.onSubmitted,
    this.autofillHints,
    this.enabled = true,
  });

  final TextEditingController controller;
  final String label;
  final String? hint;
  final IconData? icon;
  final bool obscure;
  final Widget? suffixIcon;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final ValueChanged<String>? onSubmitted;
  final List<String>? autofillHints;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      obscureText: obscure,
      enabled: enabled,
      keyboardType: keyboardType,
      textInputAction: textInputAction,
      onSubmitted: onSubmitted,
      autofillHints: autofillHints,
      style: const TextStyle(color: AppColors.textPrimary),
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        prefixIcon: icon == null ? null : Icon(icon, size: 20),
        suffixIcon: suffixIcon,
      ),
    );
  }
}

/// The primary pill button: accent face, on-accent label, ambient glow.
class AuthPrimaryButton extends StatelessWidget {
  const AuthPrimaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.loading = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    return PressableScale(
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppRadius.full),
          boxShadow: AppGlow.soft,
        ),
        child: ElevatedButton(
          onPressed: loading ? null : onPressed,
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.accent,
            foregroundColor: AppColors.onAccent,
            disabledBackgroundColor: AppColors.accentGlow(0.45),
            disabledForegroundColor: AppColors.onAccent,
            elevation: 0,
            minimumSize: const Size.fromHeight(54),
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xl,
              vertical: AppSpacing.lg,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.full),
            ),
            textStyle: const TextStyle(
              fontWeight: FontWeight.w700,
              letterSpacing: 0.6,
            ),
          ),
          child: loading
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: AppColors.onAccent,
                  ),
                )
              : Text(label, textAlign: TextAlign.center),
        ),
      ),
    );
  }
}

/// "Or continue with" between the primary action and the social buttons.
class AuthOrDivider extends StatelessWidget {
  const AuthOrDivider({super.key});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        const Expanded(child: Divider(color: AppColors.divider)),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
          child: Text(
            'Or continue with',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: AppColors.textTertiary),
          ),
        ),
        const Expanded(child: Divider(color: AppColors.divider)),
      ],
    );
  }
}

/// Google and Apple side by side. Both are flexible-width, so text
/// scaling never forces a fixed-height row.
class AuthSocialRow extends StatelessWidget {
  const AuthSocialRow({
    super.key,
    required this.onGoogle,
    required this.onApple,
  });

  final VoidCallback? onGoogle;
  final VoidCallback? onApple;

  Widget _button({
    required AppBrand brand,
    required String label,
    required VoidCallback? onPressed,
  }) {
    return OutlinedButton.icon(
      onPressed: onPressed,
      icon: BrandIcon(brand: brand, size: 20),
      label: Text(label),
      style: OutlinedButton.styleFrom(
        foregroundColor: AppColors.textPrimary,
        side: const BorderSide(color: AppColors.divider),
        minimumSize: const Size.fromHeight(48),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.md,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.full),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: PressableScale(
            child: _button(
              brand: AppBrand.google,
              label: 'Google',
              onPressed: onGoogle,
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.md),
        Expanded(
          child: PressableScale(
            child: _button(
              brand: AppBrand.apple,
              label: 'Apple',
              onPressed: onApple,
            ),
          ),
        ),
      ],
    );
  }
}

/// An inline failure message, in the app's danger colours.
class AuthErrorBanner extends StatelessWidget {
  const AuthErrorBanner({super.key, required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: AppColors.danger.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: AppColors.danger),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(
            LucideIcons.circleAlert,
            color: AppColors.danger,
            size: 18,
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                color: AppColors.danger,
                fontSize: 13,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A text-only navigation link between the auth screens.
class AuthLink extends StatelessWidget {
  const AuthLink({
    super.key,
    required this.label,
    required this.onPressed,
    this.subtle = false,
    this.icon,
  });

  final String label;
  final VoidCallback? onPressed;

  /// Tertiary styling for the installer link: present, but not competing
  /// with account actions.
  final bool subtle;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final color = subtle ? AppColors.textTertiary : AppColors.accent;

    final text = Text(
      label,
      textAlign: TextAlign.center,
      style: TextStyle(color: color),
    );

    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        foregroundColor: color,
        minimumSize: const Size(0, 44),
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      ),
      child: icon == null
          ? text
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 16, color: color),
                const SizedBox(width: AppSpacing.xs),
                Flexible(child: text),
              ],
            ),
    );
  }
}
