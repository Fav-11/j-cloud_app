// lib/screens/auth/sign_in_screen.dart
//
// Sign in: email + password, remember-me (prefill only), the primary
// sign-in action, Google/Apple, and the links to the other two auth
// screens. All logic lives in LoginScreen; this file is presentation.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../theme/app_colors.dart';
import '../../theme/app_tokens.dart';
import 'auth_scaffold.dart';

class SignInScreen extends StatefulWidget {
  const SignInScreen({
    super.key,
    required this.emailController,
    required this.passwordController,
    required this.rememberMe,
    required this.onRememberMeChanged,
    required this.isLoading,
    required this.errorMessage,
    required this.onSubmit,
    required this.onGoogle,
    required this.onApple,
    required this.onForgotPassword,
    required this.onSignUp,
    required this.onDownloadServer,
  });

  final TextEditingController emailController;
  final TextEditingController passwordController;
  final bool rememberMe;
  final ValueChanged<bool> onRememberMeChanged;
  final bool isLoading;
  final String? errorMessage;
  final VoidCallback onSubmit;
  final VoidCallback onGoogle;
  final VoidCallback onApple;
  final VoidCallback onForgotPassword;
  final VoidCallback onSignUp;
  final VoidCallback onDownloadServer;

  @override
  State<SignInScreen> createState() => _SignInScreenState();
}

class _SignInScreenState extends State<SignInScreen> {
  bool _obscurePassword = true;

  void _submit() {
    if (!widget.isLoading) widget.onSubmit();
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
                'Welcome Back!',
                textAlign: TextAlign.center,
                style: textTheme.headlineMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.4,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                'Sign in to access your personal cloud.',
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
              AuthTextField(
                controller: widget.emailController,
                label: 'Email address',
                hint: 'example@gmail.com',
                icon: LucideIcons.mail,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.next,
                onSubmitted: (_) => FocusScope.of(context).nextFocus(),
                autofillHints: const [AutofillHints.email],
                enabled: !widget.isLoading,
              ),
              const SizedBox(height: AppSpacing.md),
              AuthTextField(
                controller: widget.passwordController,
                label: 'Password',
                hint: 'Enter your password',
                icon: LucideIcons.lock,
                obscure: _obscurePassword,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _submit(),
                autofillHints: const [AutofillHints.password],
                enabled: !widget.isLoading,
                suffixIcon: IconButton(
                  tooltip:
                      _obscurePassword ? 'Show password' : 'Hide password',
                  onPressed: () => setState(
                    () => _obscurePassword = !_obscurePassword,
                  ),
                  icon: Icon(
                    _obscurePassword
                        ? LucideIcons.eyeOff
                        : LucideIcons.eye,
                    size: 20,
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.xs,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Checkbox(
                        value: widget.rememberMe,
                        onChanged: widget.isLoading
                            ? null
                            : (value) => widget.onRememberMeChanged(
                                  value ?? false,
                                ),
                      ),
                      Text(
                        'Remember me',
                        style: textTheme.bodyMedium?.copyWith(
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                  TextButton(
                    onPressed:
                        widget.isLoading ? null : widget.onForgotPassword,
                    style: TextButton.styleFrom(
                      foregroundColor: AppColors.accent,
                      minimumSize: const Size(0, 40),
                    ),
                    child: const Text('Forgot Password?'),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.lg),
              AuthPrimaryButton(
                label: 'SIGN IN',
                loading: widget.isLoading,
                onPressed: _submit,
              ),
              const SizedBox(height: AppSpacing.xl),
              const AuthOrDivider(),
              const SizedBox(height: AppSpacing.lg),
              AuthSocialRow(
                onGoogle: widget.isLoading ? null : widget.onGoogle,
                onApple: widget.isLoading ? null : widget.onApple,
              ),
              const SizedBox(height: AppSpacing.xxl),
              AuthLink(
                label: "Don't have an account? Sign up",
                onPressed: widget.isLoading ? null : widget.onSignUp,
              ),
              const SizedBox(height: AppSpacing.xs),
              // Public installer link: available before sign-in and
              // deliberately not tied to account creation.
              AuthLink(
                label: 'Download Windows Server',
                icon: LucideIcons.download,
                subtle: true,
                onPressed: widget.isLoading ? null : widget.onDownloadServer,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
