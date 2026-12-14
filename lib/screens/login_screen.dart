// lib/screens/login_screen.dart
//
// The auth entry point. LoginScreen is a const-constructible shell that
// shows one of three screens — Sign in, Create account, Forgot password —
// and keeps every network/auth behaviour exactly as it was:
//
//   * ApiService.loginResult / registerResult
//   * ApiService.fetchSubscriptionStatus (warms the plan cache)
//   * ApiService.hasValidLocalSession -> RootShell(showPairPrompt:)
//   * Google through googleSignInResult + the link dialog + linkGoogleResult
//
// Presentation lives in lib/screens/auth/.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/api_service.dart';
import '../services/cloud/google_drive_service.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../widgets/app_snack_bar.dart';
import 'auth/create_account_screen.dart';
import 'auth/forgot_password_screen.dart';
import 'auth/sign_in_screen.dart';
import 'root_shell.dart';

/// Public Windows Server installer page. The same URL is used by the
/// Settings tile; downloading it does not require an account.
const String _windowsServerDownloadUrl =
    'https://jcloudweb.jtechcloud.workers.dev/download';

/// Prefill only: the typed email is remembered locally so the sign-in
/// form is ready next time. It promises no session semantics.
const String _rememberedEmailKey = 'auth_remembered_email';

enum _AuthMode { signIn, register, forgotPassword }

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _nameCtrl = TextEditingController();
  final _emailCtrl = TextEditingController();
  final _passCtrl = TextEditingController();

  // The reset flow's own fields: they must not reuse _passCtrl, which
  // holds the sign-in password and is still remembered for the email
  // prefill the moment the user switches back.
  final _resetCodeCtrl = TextEditingController();
  final _resetNewPasswordCtrl = TextEditingController();

  _AuthMode _mode = _AuthMode.signIn;

  bool _isLoading = false;
  bool _rememberMe = false;

  String? _errorMessage;

  /// Which step of the reset flow is on screen. Starts at email entry.
  ResetStep _resetStep = ResetStep.email;

  /// The neutral status line: the server's constant answer, or the
  /// confirmation that the password changed.
  String? _resetStatusMessage;

  /// True once the new password was accepted. Shows the done panel
  /// instead of the form so a consumed code cannot be replayed.
  bool _resetComplete = false;

  /// True when the server handed the code back in the request response
  /// (STAGE6 Option A′: this phone proved the account's live session,
  /// so the code did not need the mailbox). Keeps the screen's wording
  /// honest about where the code came from.
  bool _resetCodeDeliveredInApp = false;

  @override
  void initState() {
    super.initState();
    _loadRememberedEmail();
  }

  Future<void> _loadRememberedEmail() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_rememberedEmailKey);

    if (!mounted || saved == null || saved.isEmpty) return;

    // Never overwrite something the user has already typed while the
    // preference load was in flight.
    if (_emailCtrl.text.isNotEmpty) return;

    setState(() {
      _emailCtrl.text = saved;
      _rememberMe = true;
    });
  }

  Future<void> _persistRememberedEmail(String email) async {
    final prefs = await SharedPreferences.getInstance();

    if (_rememberMe) {
      await prefs.setString(_rememberedEmailKey, email);
    } else {
      await prefs.remove(_rememberedEmailKey);
    }
  }

  void _showMode(_AuthMode mode) {
    setState(() {
      _mode = mode;
      _errorMessage = null;
      _resetResetFlow();
    });
  }

  /// Puts the reset flow back to its first step. Called when leaving
  /// or re-entering the screen so a half-finished code exchange can
  /// never be finished by someone else holding the phone.
  void _resetResetFlow() {
    _resetStep = ResetStep.email;
    _resetStatusMessage = null;
    _resetComplete = false;
    _resetCodeDeliveredInApp = false;
    _resetCodeCtrl.clear();
    _resetNewPasswordCtrl.clear();
  }

  /// Opens the public installer page without creating or signing in to
  /// an account. Account access remains required for pairing and files.
  Future<void> _downloadWindowsServer() async {
    final messenger = ScaffoldMessenger.of(context);
    final uri = Uri.parse(_windowsServerDownloadUrl);

    try {
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      } else {
        AppSnackBar.error(
          messenger,
          'Could not open the download page. Try again later.',
        );
      }
    } catch (_) {
      AppSnackBar.error(
        messenger,
        'Could not open the download page. Try again later.',
      );
    }
  }

  Future<void> _submit() async {
    if (_isLoading) return;

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    final email = _emailCtrl.text.trim();
    final password = _passCtrl.text.trim();
    final name = _nameCtrl.text.trim();
    final registering = _mode == _AuthMode.register;

    if (email.isEmpty ||
        password.isEmpty ||
        (registering && name.isEmpty)) {
      if (!mounted) return;

      setState(() {
        _errorMessage = 'Please fill in all fields';
        _isLoading = false;
      });

      return;
    }

    // D06 (Batch 4b): the typed versions say why sign-in failed.
    final result = registering
        ? await ApiService.registerResult(email, name, password)
        : await ApiService.loginResult(email, password);

    if (!mounted) return;

    setState(() => _isLoading = false);

    if (result.isSuccess) {
      if (!registering) {
        await _persistRememberedEmail(email);
      }

      // Warms the plan cache for the rest of the app.
      await ApiService.fetchSubscriptionStatus();

      // ------------------------------------------------------------
      // A1 (login path): being signed in must not depend on the laptop.
      //
      // The account lives on the Online Backend, reachable whether or
      // not the laptop is on. The previous behaviour sent a signed-in
      // user to the pairing screen whenever the laptop was unreachable —
      // a dead end, since pairing itself needs the laptop.
      //
      // Now: always continue into the app. If this phone is not yet
      // paired (or the laptop is off), the user lands in RootShell with
      // a persistent prompt to pair, and account/billing still work.
      // ------------------------------------------------------------

      final alreadyPaired = await ApiService.hasValidLocalSession();

      if (!mounted) return;

      // A temporary verification failure is not evidence of lost
      // pairing: do not greet a paired user with the pair prompt during
      // an outage.
      final showPairPrompt =
          !alreadyPaired && !ApiService.lastLocalSessionCheckTemporary;

      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => RootShell(showPairPrompt: showPairPrompt),
        ),
      );
    } else {
      setState(() {
        _errorMessage =
            result.failure?.message ?? 'Sign-in failed. Please try again.';
      });
    }
  }

  Future<void> _sendResetCode() async {
    if (_isLoading) return;

    final email = _emailCtrl.text.trim();

    if (!_looksLikeEmail(email)) {
      setState(() {
        _errorMessage = 'Enter a valid email address.';
        _resetStatusMessage = null;
        _resetComplete = false;
        _resetStep = ResetStep.email;
      });
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
      _resetStatusMessage = null;
      _resetComplete = false;
    });

    // The service layer owns the truth about this feature. The backend
    // answers one constant body whether or not an account owns the
    // address, so success says only that the request was accepted.
    final result = await ApiService.requestPasswordResetResult(email);

    if (!mounted) return;

    setState(() {
      _isLoading = false;

      if (result.success) {
        _resetStep = ResetStep.code;
        _resetStatusMessage = result.message;
        // A returned code travels in the app, so it is filled in for the
        // user instead of asked for; without one the field stays empty
        // and the emailed-code rule applies.
        _resetCodeDeliveredInApp = result.resetCode != null;
        _resetCodeCtrl.text = result.resetCode ?? '';
        _resetNewPasswordCtrl.clear();
      } else {
        _resetStep = ResetStep.email;
        _errorMessage = result.message;
      }
    });
  }

  /// Swaps the emailed code plus a new password for a working one, and
  /// signs every existing session out.
  Future<void> _confirmResetCode() async {
    if (_isLoading) return;

    final email = _emailCtrl.text.trim();
    final code = _resetCodeCtrl.text.trim();
    final password = _resetNewPasswordCtrl.text;

    if (code.length != 5 || int.tryParse(code) == null) {
      setState(() {
        _errorMessage = 'Enter the 5-digit code from your email.';
      });
      return;
    }

    if (password.length < 8) {
      setState(() {
        _errorMessage = 'Use at least 8 characters.';
      });
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    final result = await ApiService.confirmPasswordResetResult(
      email: email,
      code: code,
      newPassword: password,
    );

    if (!mounted) return;

    setState(() {
      _isLoading = false;

      if (result.success) {
        _resetComplete = true;
        _resetStatusMessage = result.message;
        // The new password is now on the server; it must not linger in
        // a controller on a device that is about to be handed back.
        _resetNewPasswordCtrl.clear();
        _resetCodeCtrl.clear();
      } else {
        _errorMessage = result.message;
      }
    });
  }

  bool _looksLikeEmail(String value) {
    return RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(value);
  }

  void _showAppleUnavailable() {
    AppSnackBar.show(
      ScaffoldMessenger.of(context),
      "Sign in with Apple isn't available yet. Use Google or your email.",
    );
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
    await ApiService.fetchSubscriptionStatus();

    final alreadyPaired = await ApiService.hasValidLocalSession();

    if (!mounted) return;

    final showPairPrompt =
        !alreadyPaired && !ApiService.lastLocalSessionCheckTemporary;

    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => RootShell(showPairPrompt: showPairPrompt),
      ),
    );
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _emailCtrl.dispose();
    _passCtrl.dispose();
    _resetCodeCtrl.dispose();
    _resetNewPasswordCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    switch (_mode) {
      case _AuthMode.signIn:
        return SignInScreen(
          emailController: _emailCtrl,
          passwordController: _passCtrl,
          rememberMe: _rememberMe,
          onRememberMeChanged: (value) =>
              setState(() => _rememberMe = value),
          isLoading: _isLoading,
          errorMessage: _errorMessage,
          onSubmit: _submit,
          onGoogle: _continueWithGoogle,
          onApple: _showAppleUnavailable,
          onForgotPassword: () => _showMode(_AuthMode.forgotPassword),
          onSignUp: () => _showMode(_AuthMode.register),
          onDownloadServer: _downloadWindowsServer,
        );
      case _AuthMode.register:
        return CreateAccountScreen(
          nameController: _nameCtrl,
          emailController: _emailCtrl,
          passwordController: _passCtrl,
          isLoading: _isLoading,
          errorMessage: _errorMessage,
          onSubmit: _submit,
          onGoogle: _continueWithGoogle,
          onApple: _showAppleUnavailable,
          onSignIn: () => _showMode(_AuthMode.signIn),
        );
      case _AuthMode.forgotPassword:
        return ForgotPasswordScreen(
          emailController: _emailCtrl,
          codeController: _resetCodeCtrl,
          newPasswordController: _resetNewPasswordCtrl,
          step: _resetStep,
          isLoading: _isLoading,
          errorMessage: _errorMessage,
          statusMessage: _resetStatusMessage,
          resetComplete: _resetComplete,
          codeDeliveredInApp: _resetCodeDeliveredInApp,
          onSendCode: _sendResetCode,
          onConfirmCode: _confirmResetCode,
          onUseDifferentEmail: () => setState(_resetResetFlow),
          onSignIn: () => _showMode(_AuthMode.signIn),
          onGoogle: _continueWithGoogle,
        );
    }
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
