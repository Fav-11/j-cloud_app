// lib/screens/login_screen.dart
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../widgets/brand_icon.dart';
import '../widgets/entrance_item.dart';
import '../widgets/pressable_scale.dart';
import '../services/api_service.dart';
import '../services/cloud/google_drive_service.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';

import 'root_shell.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _emailCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  final _userCtrl = TextEditingController();

  bool _isRegistering = false;
  bool _isLoading = false;
  String? _errorMessage;

  Future<void> _submit() async {
    if (_isLoading) return;

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    final email = _emailCtrl.text.trim();
    final password = _passCtrl.text.trim();
    final username = _userCtrl.text.trim();

    if (email.isEmpty ||
        password.isEmpty ||
        (_isRegistering && username.isEmpty)) {
      if (!mounted) return;

      setState(() {
        _errorMessage = 'Please fill in all fields';
        _isLoading = false;
      });

      return;
    }

    // D06 (Batch 4b): the typed versions say why sign-in failed.
    final result = _isRegistering
        ? await ApiService.registerResult(
            email,
            username,
            password,
          )
        : await ApiService.loginResult(
            email,
            password,
          );

    if (!mounted) return;

    setState(() => _isLoading = false);

    if (result.isSuccess) {
      final subscription = await ApiService.fetchSubscriptionStatus();

      if (kDebugMode) {
        print('MY SUBSCRIPTION: $subscription');
      }

      // ------------------------------------------------------------
      // A1 (login path): being signed in must not depend on the laptop.
      //
      // The account lives on the Online Backend, reachable whether or not
      // the laptop is on. The previous behaviour sent a signed-in user to
      // the pairing screen whenever the laptop was unreachable - a dead
      // end, since pairing itself needs the laptop.
      //
      // Now: always continue into the app. If this phone is not yet paired
      // (or the laptop is off), the user lands in RootShell with a
      // persistent prompt to pair, and account/billing still work.
      // ------------------------------------------------------------

      final alreadyPaired = await ApiService.hasValidLocalSession();

      if (!mounted) return;

      // A temporary verification failure is not evidence of lost pairing:
      // do not greet a paired user with the pair prompt during an outage.
      final showPairPrompt =
          !alreadyPaired && !ApiService.lastLocalSessionCheckTemporary;

      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => RootShell(
            showPairPrompt: showPairPrompt,
          ),
        ),
      );
    } else {
      setState(() {
        _errorMessage =
            result.failure?.message ?? 'Sign-in failed. Please try again.';
      });
    }
  }

  // ------------------------------------------------------------
  // F7: CONTINUE WITH GOOGLE
  // ------------------------------------------------------------

  /// Signs in with Google, or creates an account. If the email already
  /// has a My Cloud account, Google is only linked after that account's
  /// password is entered once.
  Future<void> _continueWithGoogle() async {
    if (_isLoading) return;

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    final GoogleIdentity google;

    try {
      google = await GoogleDriveService.instance.signInIdToken();
    } on GoogleDriveException catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _errorMessage = e.cancelled ? null : e.message;
      });
      return;
    }

    final result = await ApiService.googleSignInResult(google.idToken);

    if (!mounted) return;

    if (result.isSuccess) {
      setState(() => _isLoading = false);
      await _enterApp();
      return;
    }

    if (result.failure?.code == 'google_link_required') {
      setState(() => _isLoading = false);
      await _linkGoogle(google);
      return;
    }

    setState(() {
      _isLoading = false;
      _errorMessage =
          result.failure?.message ?? 'Google sign-in failed. Please try again.';
    });
  }

  /// Asks for the existing account's password, then links Google to it.
  Future<void> _linkGoogle(GoogleIdentity google) async {
    final password = await showDialog<String>(
      context: context,
      builder: (_) => _LinkGoogleDialog(email: google.email),
    );

    if (password == null || password.isEmpty || !mounted) return;

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    final result = await ApiService.linkGoogleResult(google.idToken, password);

    if (!mounted) return;

    setState(() => _isLoading = false);

    if (result.isSuccess) {
      await _enterApp();
    } else {
      setState(() {
        _errorMessage =
            result.failure?.message ?? 'Linking failed. Please try again.';
      });
    }
  }

  /// After a Google sign-in: the same steps as after an email sign-in.
  Future<void> _enterApp() async {
    final subscription = await ApiService.fetchSubscriptionStatus();

    if (kDebugMode) {
      print('MY SUBSCRIPTION: $subscription');
    }

    final alreadyPaired = await ApiService.hasValidLocalSession();

    if (!mounted) return;

    final showPairPrompt =
        !alreadyPaired && !ApiService.lastLocalSessionCheckTemporary;

    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => RootShell(
          showPairPrompt: showPairPrompt,
        ),
      ),
    );
  }

  @override
  void dispose() {
    _emailCtrl.dispose();
    _passCtrl.dispose();
    _userCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xl,
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // One subtle arrival for the whole auth column (one
                // shot, zero stagger, transform+opacity only).
                EntranceItem(
                  index: 0,
                  child: Image.asset(
                    'assets/brand/jc_logo.png',
                    height: 70,
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                Text(
                  'j-CLOUD',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineLarge?.copyWith(
                        letterSpacing: 2.0,
                        fontWeight: FontWeight.bold,
                      ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  _isRegistering
                      ? 'Create your cloud account'
                      : 'Sign in to access your personal cloud',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: AppSpacing.xxl),
                if (_errorMessage != null) ...[
                  Container(
                    padding: const EdgeInsets.all(
                      AppSpacing.md,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.red.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(
                        AppRadius.md,
                      ),
                      border: Border.all(
                        color: Colors.red.shade400,
                      ),
                    ),
                    child: Text(
                      _errorMessage!,
                      style: TextStyle(
                        color: Colors.red.shade300,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],
                if (_isRegistering) ...[
                  TextField(
                    controller: _userCtrl,
                    style: const TextStyle(
                      color: Colors.white,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'Username',
                      prefixIcon: Icon(
                        LucideIcons.user,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],
                TextField(
                  controller: _emailCtrl,
                  keyboardType: TextInputType.emailAddress,
                  style: const TextStyle(
                    color: Colors.white,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Email Address',
                    prefixIcon: Icon(
                      LucideIcons.mail,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                TextField(
                  controller: _passCtrl,
                  obscureText: true,
                  style: const TextStyle(
                    color: Colors.white,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Password',
                    prefixIcon: Icon(
                      LucideIcons.lock,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(height: AppSpacing.xl),
                // Press compress in the app motion language; the raw
                // Listener wrapper never competes with the button for
                // taps and leaves the disabled state alone.
                PressableScale(
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.accent,
                      foregroundColor: AppColors.onAccent,
                    ),
                    onPressed: _isLoading ? null : _submit,
                    child: _isLoading
                        ? const SizedBox(
                            height: 20,
                            width: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Color.fromARGB(255, 0, 0, 0),
                            ),
                          )
                        : Text(
                            _isRegistering ? 'CREATE ACCOUNT' : 'SIGN IN',
                          ),
                  ),
                ),
                // F7: sign in or create an account with Google.
                const SizedBox(height: AppSpacing.md),
                PressableScale(
                  child: OutlinedButton.icon(
                    onPressed: _isLoading ? null : _continueWithGoogle,
                    icon: const BrandIcon(brand: AppBrand.google),
                    label: const Text(
                      'CONTINUE WITH GOOGLE',
                      style: TextStyle(color: AppColors.textPrimary),
                    ),
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: AppColors.accent),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                  ),
                ),
                const SizedBox(height: AppSpacing.lg),
                PressableScale(
                  child: TextButton(
                    onPressed: _isLoading
                        ? null
                        : () {
                            setState(() {
                              _isRegistering = !_isRegistering;
                              _errorMessage = null;
                            });
                          },
                    child: Text(
                      _isRegistering
                          ? 'Already have an account? Sign In'
                          : 'Don\'t have an account? Register',
                      style: const TextStyle(
                        color: AppColors.accent,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// F7. Asks for the password of the existing My Cloud account that has
/// the same email as the Google account. Returns it, or null.
class _LinkGoogleDialog extends StatefulWidget {
  const _LinkGoogleDialog({required this.email});

  final String email;

  @override
  State<_LinkGoogleDialog> createState() => _LinkGoogleDialogState();
}

class _LinkGoogleDialogState extends State<_LinkGoogleDialog> {
  final _passCtrl = TextEditingController();

  @override
  void dispose() {
    _passCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final password = _passCtrl.text.trim();
    if (password.isEmpty) return;
    Navigator.of(context).pop(password);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppColors.surface,
      title: const Text(
        'Link your Google account',
        style: TextStyle(
          color: AppColors.textPrimary,
          fontWeight: FontWeight.bold,
        ),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${widget.email} already has a My Cloud account. Enter its '
            'My Cloud password to link Google to it. You only need to do '
            'this once.',
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 13,
              height: 1.4,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          TextField(
            controller: _passCtrl,
            obscureText: true,
            autofocus: true,
            onSubmitted: (_) => _submit(),
            style: const TextStyle(color: AppColors.textPrimary),
            decoration: const InputDecoration(
              labelText: 'My Cloud password',
              prefixIcon: Icon(
                LucideIcons.lock,
                color: AppColors.textSecondary,
              ),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          onPressed: _submit,
          child: const Text('Link'),
        ),
      ],
    );
  }
}
