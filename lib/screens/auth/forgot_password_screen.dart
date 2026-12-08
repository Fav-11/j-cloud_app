// lib/screens/auth/forgot_password_screen.dart
//
// Forgot password: email entry and a send-code action. The online
// backend has no reset endpoint, table or delivery channel yet, so the
// screen never claims a code was sent: after validation it shows an
// honest inline panel and points at Google sign-in, which is wired.
// All logic lives in LoginScreen; this file is presentation.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../theme/app_colors.dart';
import '../../theme/app_tokens.dart';
import '../../widgets/brand_icon.dart';
import 'auth_scaffold.dart';

class ForgotPasswordScreen extends StatelessWidget {
  const ForgotPasswordScreen({
    super.key,
    required this.emailController,
    required this.isLoading,
    required this.errorMessage,
    required this.resetMessage,
    required this.resetVisible,
    required this.onSendCode,
    required this.onSignIn,
    required this.onGoogle,
  });

  final TextEditingController emailController;
  final bool isLoading;
  final String? errorMessage;

  /// The honest answer from ApiService.requestPasswordResetResult.
  final String? resetMessage;

  /// True once a reset request has been answered (always with the
  /// feature-unavailable panel today).
  final bool resetVisible;

  final VoidCallback onSendCode;
  final VoidCallback onSignIn;
  final VoidCallback onGoogle;

  void _submit(VoidCallback action) {
    if (!isLoading) action();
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
                'Forgot Password?',
                textAlign: TextAlign.center,
                style: textTheme.headlineMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.4,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                "Enter your email and we'll send you a verification code.",
                textAlign: TextAlign.center,
                style: textTheme.bodyMedium?.copyWith(
                  color: AppColors.textSecondary,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: AppSpacing.xxxl),
              if (errorMessage != null) ...[
                AuthErrorBanner(message: errorMessage!),
                const SizedBox(height: AppSpacing.md),
              ],
              AuthTextField(
                controller: emailController,
                label: 'Email address',
                hint: 'example@gmail.com',
                icon: LucideIcons.mail,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _submit(onSendCode),
                autofillHints: const [AutofillHints.email],
                enabled: !isLoading,
              ),
              const SizedBox(height: AppSpacing.xxl),
              AuthPrimaryButton(
                label: 'SEND CODE',
                loading: isLoading,
                onPressed: onSendCode,
              ),
              if (resetVisible) ...[
                const SizedBox(height: AppSpacing.xl),
                _ResetUnavailablePanel(
                  message: resetMessage,
                  onGoogle: onGoogle,
                ),
              ],
              const SizedBox(height: AppSpacing.xxl),
              AuthLink(
                label: 'Already have an account? Sign In',
                onPressed: onSignIn,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The honest answer when a reset is requested today: nothing was sent,
/// and Google sign-in is the working way back into the account.
class _ResetUnavailablePanel extends StatelessWidget {
  const _ResetUnavailablePanel({
    required this.message,
    required this.onGoogle,
  });

  final String? message;
  final VoidCallback onGoogle;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;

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
              const Icon(
                LucideIcons.keyRound,
                color: AppColors.accent,
                size: 20,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  "Password reset isn't available yet",
                  style: textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            message ??
                "The reset service isn't connected yet, so no code was "
                    'sent.',
            style: textTheme.bodySmall?.copyWith(
              color: AppColors.textSecondary,
              height: 1.5,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            'No email was sent. Sign in with Google instead — it is '
                'already enabled.',
            style: textTheme.bodySmall?.copyWith(
              color: AppColors.textSecondary,
              height: 1.5,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          OutlinedButton.icon(
            onPressed: onGoogle,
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
      ),
    );
  }
}
