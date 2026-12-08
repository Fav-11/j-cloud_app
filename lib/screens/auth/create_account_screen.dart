// lib/screens/auth/create_account_screen.dart
//
// Create account: full name (the API's username), email, password, the
// primary register action, Google/Apple, and the link back to sign in.
// All logic lives in LoginScreen; this file is presentation.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../theme/app_colors.dart';
import '../../theme/app_tokens.dart';
import 'auth_scaffold.dart';

class CreateAccountScreen extends StatefulWidget {
  const CreateAccountScreen({
    super.key,
    required this.nameController,
    required this.emailController,
    required this.passwordController,
    required this.isLoading,
    required this.errorMessage,
    required this.onSubmit,
    required this.onGoogle,
    required this.onApple,
    required this.onSignIn,
  });

  final TextEditingController nameController;
  final TextEditingController emailController;
  final TextEditingController passwordController;
  final bool isLoading;
  final String? errorMessage;
  final VoidCallback onSubmit;
  final VoidCallback onGoogle;
  final VoidCallback onApple;
  final VoidCallback onSignIn;

  @override
  State<CreateAccountScreen> createState() => _CreateAccountScreenState();
}

class _CreateAccountScreenState extends State<CreateAccountScreen> {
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
                'Create Your Account?',
                textAlign: TextAlign.center,
                style: textTheme.headlineMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.4,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                'Create your account to keep your files in one private cloud.',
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
                controller: widget.nameController,
                label: 'Full Name',
                hint: 'Alex Smith',
                icon: LucideIcons.userRound,
                textInputAction: TextInputAction.next,
                onSubmitted: (_) => FocusScope.of(context).nextFocus(),
                autofillHints: const [AutofillHints.name],
                enabled: !widget.isLoading,
              ),
              const SizedBox(height: AppSpacing.md),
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
                hint: 'Choose a password',
                icon: LucideIcons.lock,
                obscure: _obscurePassword,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _submit(),
                autofillHints: const [AutofillHints.newPassword],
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
              const SizedBox(height: AppSpacing.xxl),
              AuthPrimaryButton(
                label: 'REGISTER',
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
