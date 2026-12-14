// lib/screens/auth/forgot_password_screen.dart
//
// Forgot password, in two steps. Step one asks for the email and asks
// the online backend for a code; step two exchanges that code plus a new
// password. Both steps call ApiService; all logic lives in LoginScreen
// and this file is presentation only.
//
// The backend answers one constant message whether or not an account
// owns the address, so this screen never claims "no such account" and
// never claims an email was delivered to a real mailbox. It says a code
// was requested, which is the only thing the server actually knows.
// Expiry (15 minutes) and the wrong-guess limit (5 tries per code) are
// the server's, and are shown because they are what the user needs.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../theme/app_colors.dart';
import '../../theme/app_tokens.dart';
import '../../widgets/brand_icon.dart';
import 'auth_scaffold.dart';

/// Which step of the reset flow is on screen.
enum ResetStep {
  /// Email entry and the send-code action.
  email,

  /// The 5-digit code plus the new password.
  code,
}

class ForgotPasswordScreen extends StatefulWidget {
  const ForgotPasswordScreen({
    super.key,
    required this.emailController,
    required this.codeController,
    required this.newPasswordController,
    required this.step,
    required this.isLoading,
    required this.errorMessage,
    required this.statusMessage,
    required this.resetComplete,
    required this.codeDeliveredInApp,
    required this.onSendCode,
    required this.onConfirmCode,
    required this.onUseDifferentEmail,
    required this.onSignIn,
    required this.onGoogle,
  });

  final TextEditingController emailController;
  final TextEditingController codeController;
  final TextEditingController newPasswordController;

  final ResetStep step;
  final bool isLoading;

  /// A failure the user has to act on (bad address, wrong code, short
  /// password, unreachable server).
  final String? errorMessage;

  /// A neutral status line: the server's constant answer, or the
  /// confirmation that the password changed.
  final String? statusMessage;

  /// True once confirm succeeded. Shows the done panel instead of the
  /// form so a second tap cannot spend a consumed code.
  final bool resetComplete;

  /// True when the server returned the code in its own answer (STAGE6
  /// Option A′): this phone proved the account's live session, so the
  /// code exists here rather than in a mailbox. Presentation only -
  /// every claim about the account still comes from the server.
  final bool codeDeliveredInApp;

  final VoidCallback onSendCode;
  final VoidCallback onConfirmCode;
  final VoidCallback onUseDifferentEmail;
  final VoidCallback onSignIn;
  final VoidCallback onGoogle;

  @override
  State<ForgotPasswordScreen> createState() => _ForgotPasswordScreenState();
}

class _ForgotPasswordScreenState extends State<ForgotPasswordScreen> {
  bool _obscureNewPassword = true;

  void _submit(VoidCallback action) {
    if (!widget.isLoading) action();
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;

    return AuthScaffold(
      child: AuthTheme(
        child: AutofillGroup(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Center(child: AuthLogo()),
              const SizedBox(height: AppSpacing.lg),
              Text(
                widget.step == ResetStep.code
                    ? 'Enter Your Code'
                    : 'Forgot Password?',
                textAlign: TextAlign.center,
                style: textTheme.headlineMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.4,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                widget.step == ResetStep.code
                    ? (widget.codeDeliveredInApp
                        ? 'Enter the 5-digit code we sent you in this '
                            'app, then choose a new password.'
                        : 'Enter the 5-digit code from your email and '
                            'choose a new password.')
                    : "Enter your email and we'll send you a "
                        '5-digit verification code.',
                textAlign: TextAlign.center,
                style: textTheme.bodyMedium?.copyWith(
                  color: AppColors.textSecondary,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: AppSpacing.xxxl),
              if (widget.errorMessage != null) ...[
                AuthErrorBanner(message: widget.errorMessage!),
                const SizedBox(height: AppSpacing.md),
              ],
              if (widget.statusMessage != null) ...[
                _ResetInfoPanel(
                  message: widget.statusMessage!,
                  done: widget.resetComplete,
                  inApp: widget.codeDeliveredInApp,
                  icon: widget.resetComplete
                      ? LucideIcons.circleCheck
                      : LucideIcons.keyRound,
                ),
                const SizedBox(height: AppSpacing.md),
              ],
              if (widget.resetComplete) ...[
                const SizedBox(height: AppSpacing.xl),
                AuthPrimaryButton(
                  label: 'BACK TO SIGN IN',
                  onPressed: widget.onSignIn,
                ),
              ] else if (widget.step == ResetStep.code) ...[
                AuthTextField(
                  controller: widget.codeController,
                  label: '5-digit code',
                  hint: '12345',
                  icon: LucideIcons.shieldCheck,
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.next,
                  maxLength: 5,
                  onSubmitted: (_) => FocusScope.of(context).nextFocus(),
                  enabled: !widget.isLoading,
                ),
                const SizedBox(height: AppSpacing.md),
                AuthTextField(
                  controller: widget.newPasswordController,
                  label: 'New password',
                  hint: 'At least 8 characters',
                  icon: LucideIcons.lock,
                  obscure: _obscureNewPassword,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _submit(widget.onConfirmCode),
                  autofillHints: const [AutofillHints.newPassword],
                  enabled: !widget.isLoading,
                  suffixIcon: IconButton(
                    tooltip: _obscureNewPassword
                        ? 'Show password'
                        : 'Hide password',
                    onPressed: () => setState(
                      () => _obscureNewPassword = !_obscureNewPassword,
                    ),
                    icon: Icon(
                      _obscureNewPassword
                          ? LucideIcons.eyeOff
                          : LucideIcons.eye,
                      size: 20,
                    ),
                  ),
                ),
                const SizedBox(height: AppSpacing.xxl),
                AuthPrimaryButton(
                  label: 'RESET PASSWORD',
                  loading: widget.isLoading,
                  onPressed: widget.onConfirmCode,
                ),
                const SizedBox(height: AppSpacing.md),
                AuthLink(
                  label: 'Use a different email',
                  onPressed:
                      widget.isLoading ? null : widget.onUseDifferentEmail,
                ),
              ] else ...[
                AuthTextField(
                  controller: widget.emailController,
                  label: 'Email address',
                  hint: 'example@gmail.com',
                  icon: LucideIcons.mail,
                  keyboardType: TextInputType.emailAddress,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _submit(widget.onSendCode),
                  autofillHints: const [AutofillHints.email],
                  enabled: !widget.isLoading,
                ),
                const SizedBox(height: AppSpacing.xxl),
                AuthPrimaryButton(
                  label: 'SEND CODE',
                  loading: widget.isLoading,
                  onPressed: widget.onSendCode,
                ),
                const SizedBox(height: AppSpacing.xl),
                OutlinedButton.icon(
                  onPressed: widget.isLoading ? null : widget.onGoogle,
                  icon: const BrandIcon(brand: AppBrand.google, size: 20),
                  label: const Text('Continue with Google'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.textPrimary,
                    side: const BorderSide(color: AppColors.divider),
                    minimumSize: const Size.fromHeight(48),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppRadius.full),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: AppSpacing.xxl),
              AuthLink(
                label: 'Already have an account? Sign In',
                onPressed: widget.isLoading ? null : widget.onSignIn,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A neutral status panel: what the server actually said, in the app's
/// own wording, without claiming an email reached a real mailbox.
class _ResetInfoPanel extends StatelessWidget {
  const _ResetInfoPanel({
    required this.message,
    required this.done,
    required this.inApp,
    required this.icon,
  });

  final String message;
  final bool done;

  /// True when the code arrived in this app, which changes only the
  /// wording - never what the panel claims to know.
  final bool inApp;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final color = done ? AppColors.success : AppColors.accent;

    return Container(
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: AppColors.surfaceLight,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: AppColors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                icon,
                color: color,
                size: 20,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child:                Text(
                  done
                      ? 'Password updated'
                      : (inApp ? 'Code delivered in this app' : 'Code requested'),
                  style: textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            done
                ? 'Every session on this account was signed out. Sign in '
                    'with your new password.'
                : '$message It expires in 15 minutes, and only 5 wrong '
                      'guesses are allowed before you need a new code.',
            style: textTheme.bodySmall?.copyWith(
              color: AppColors.textSecondary,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }
}