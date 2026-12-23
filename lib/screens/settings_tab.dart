// lib/screens/settings_tab.dart
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:url_launcher/url_launcher.dart';
import '../services/api_service.dart';
import '../services/cloud/google_drive_service.dart';
import '../services/download_location_service.dart';
import '../services/online_service.dart';
import '../services/transfer_history_store.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../widgets/app_snack_bar.dart';
import '../widgets/app_update_card.dart';
import '../widgets/delayed_spinner.dart';
import '../widgets/restart_laptop_server_tile.dart';
import 'subscription_screen.dart';
import 'allowed_folders_screen.dart';
import 'devices_screen.dart';
import 'pairing_screen.dart';
import 'connected_accounts_screen.dart';
import 'notification_settings_screen.dart';
import 'delete_account_dialog.dart';

/// Deletes the online account and then clears only that account's local
/// terminal-transfer history. The account id is captured first because a
/// successful deletion clears the session that identifies the account.
Future<bool> deleteAccountAndClearTransferHistory({
  required Future<String?> Function() getAccountId,
  required Future<bool> Function() deleteAccount,
  Future<bool> Function(String accountId)? clearHistory,
}) async {
  final accountId = await getAccountId();
  final deleted = await deleteAccount();

  if (!deleted || accountId == null || accountId.isEmpty) return deleted;

  try {
    await (clearHistory ?? TransferHistoryStore.instance.clearForAccount)(
      accountId,
    );
  } catch (_) {
    // The account is already deleted. Local history cleanup is best-effort
    // and must not turn that success into a reported deletion failure.
  }

  return true;
}

class SettingsTab extends StatefulWidget {
  const SettingsTab({super.key, this.activeTab});

  /// RootShell's current tab index; forwarded to the update card so it
  /// re-checks whenever the Settings tab becomes visible.
  final ValueListenable<int>? activeTab;

  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  Map<String, dynamic>? _profile;

  /// Why the account could not be loaded (null when it loaded).
  String? _profileError;
  bool _isLoading = true;

  // Reactivation state, read from the laptop's /api/v1/system/info.
  bool _reactivationRequired = false;
  bool _isReactivating = false;

  // F7: sign-in methods of this account (null = unknown / signed out).
  Map<String, bool>? _authMethods;
  bool _isSettingPassword = false;
  bool _isChangingPassword = false;

  // Persistent email-verification evidence.
  bool _isVerifyingEmail = false;

  // Delete account confirmation.
  bool _isDeletingAccount = false;

  // Where finished downloads are copied to (null = the app's own folder).
  DownloadLocation? _downloadLocation;
  bool _isChoosingDownloadFolder = false;

  @override
  void initState() {
    super.initState();
    _loadProfile();
    _loadReactivationState();
    _loadDownloadLocation();

    // F5: the laptop-side reactivation probe retries once when
    // resolution reconnects the laptop. Online-backend sections are
    // deliberately untouched: they are reachable even when the laptop
    // is off (A1).
    ApiService.connectionRestored.addListener(_onConnectionRestored);
  }

  @override
  void dispose() {
    ApiService.connectionRestored.removeListener(_onConnectionRestored);

    super.dispose();
  }

  void _onConnectionRestored() {
    if (!ApiService.connectionRestored.value || !mounted) return;

    _loadReactivationState();
  }

  Future<void> _loadDownloadLocation() async {
    final location = await DownloadLocationService.current();
    if (!mounted) return;
    setState(() => _downloadLocation = location);
  }

  /// Opens Android's folder picker and remembers the folder the user
  /// chooses. Finished downloads are copied there afterwards.
  Future<void> _chooseDownloadFolder() async {
    if (_isChoosingDownloadFolder) return;

    final messenger = ScaffoldMessenger.of(context);
    setState(() => _isChoosingDownloadFolder = true);

    final result = await DownloadLocationService.chooseFolder();

    if (!mounted) return;
    setState(() => _isChoosingDownloadFolder = false);

    if (result == DownloadLocationResult.cancelled) return;

    if (result == DownloadLocationResult.failed) {
      AppSnackBar.error(
        messenger,
        'That folder could not be chosen. Try again.',
      );
      return;
    }

    await _loadDownloadLocation();
    AppSnackBar.success(
      messenger,
      'Downloads will go to ${_downloadLocation?.name ?? 'the chosen folder'}.',
    );
  }

  Future<void> _loadProfile() async {
    setState(() => _isLoading = true);

    final result = await OnlineService.fetchProfileResult();

    // Guard against the widget being disposed while the request was in
    // flight (e.g. a session expiry redirecting to login, or the shell
    // being replaced). Without this, setState() runs on a defunct State
    // and throws "setState() called after dispose()".
    if (!mounted) return;

    setState(() {
      _profile = result.data;
      _profileError = result.failure?.message;
      _isLoading = false;
    });

    // F7: whether this account has a password yet.
    _loadAuthMethods();
  }

  /// Shown above the account card when the account could not be
  /// loaded, with the reason, instead of silently showing defaults.
  Widget _buildProfileErrorCard() {
    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.md),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.danger, width: 2),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              _profileError ?? '',
              style: const TextStyle(color: AppColors.textPrimary),
            ),
          ),
          TextButton(
            onPressed: _isLoading ? null : _loadProfile,
            child: const Text('Try again'),
          ),
        ],
      ),
    );
  }

  /// Reads whether the laptop has been removed from the account and
  /// needs reactivation. Best-effort: a missing/failed call simply
  /// leaves the card hidden rather than blocking the screen.
  Future<void> _loadReactivationState() async {
    // F5: while offline the probe cannot succeed, so skip it and let
    // connectionRestored drive a fresh read when the laptop is back.
    if (ApiService.isOffline) return;

    final info = await ApiService.fetchSystemInfo();

    if (!mounted) return;

    setState(() {
      _reactivationRequired = info?['reactivation_required'] == true;
    });
  }

  Future<void> _reactivateLaptop() async {
    if (_isReactivating) return;

    final messenger = ScaffoldMessenger.of(context);

    setState(() => _isReactivating = true);

    final result = await ApiService.reactivateLaptop();

    if (!mounted) return;

    setState(() {
      _isReactivating = false;
      if (result.success) {
        _reactivationRequired = false;
      }
    });

    if (result.success) {
      AppSnackBar.success(messenger, result.message);
    } else {
      AppSnackBar.error(messenger, result.message);
    }
  }

  // ------------------------------------------------------------
  // F7: SET A PASSWORD (Google-only accounts)
  // ------------------------------------------------------------

  Future<void> _loadAuthMethods() async {
    final methods = await ApiService.fetchAuthMethods();

    if (!mounted) return;

    setState(() => _authMethods = methods);
  }

  /// Asks for the new password first, then a fresh Google sign-in, then
  /// sends both at once, so the server's five-minute limit is easily met.
  Future<void> _setPassword() async {
    if (_isSettingPassword) return;

    final messenger = ScaffoldMessenger.of(context);

    final password = await showDialog<String>(
      context: context,
      builder: (_) => const _SetPasswordDialog(),
    );

    if (password == null || !mounted) return;

    setState(() => _isSettingPassword = true);

    var ok = false;
    String message;

    try {
      final google = await GoogleDriveService.instance.signInIdToken();
      final result =
          await ApiService.setPasswordResult(google.idToken, password);
      ok = result.isSuccess;
      message = ok
          ? 'Password set. You can now also sign in with your email and password.'
          : (result.failure?.message ??
              'Could not set the password. Try again.');
    } on GoogleDriveException catch (e) {
      message =
          e.cancelled ? 'Cancelled. Your password was not set.' : e.message;
    }

    if (!mounted) return;

    setState(() => _isSettingPassword = false);

    if (ok) {
      AppSnackBar.success(messenger, message);
    } else {
      AppSnackBar.error(messenger, message);
    }

    _loadAuthMethods();
  }

  // ------------------------------------------------------------
  // STAGE6 Option D: CHANGE PASSWORD (password accounts)
  // ------------------------------------------------------------

  /// Asks for the current and the new password, then sends both; the API
  /// layer attaches the stored phone refresh token as keep_refresh_token,
  /// so this phone's session survives the server's revoke-others step.
  Future<void> _changePassword() async {
    if (_isChangingPassword) return;

    final messenger = ScaffoldMessenger.of(context);

    final passwords = await showDialog<Map<String, String>>(
      context: context,
      builder: (_) => const _ChangePasswordDialog(),
    );

    if (passwords == null || !mounted) return;

    setState(() => _isChangingPassword = true);

    final result = await ApiService.changePasswordResult(
      passwords['current']!,
      passwords['new']!,
    );

    if (!mounted) return;

    setState(() => _isChangingPassword = false);

    if (result.isSuccess) {
      AppSnackBar.success(
        messenger,
        'Password changed. Other sessions have been signed out.',
      );
    } else {
      AppSnackBar.error(
        messenger,
        result.failure?.message ??
            'Could not change the password. Try again.',
      );
    }

    _loadAuthMethods();
  }

  // ------------------------------------------------------------
  // EMAIL VERIFICATION
  // ------------------------------------------------------------

  /// Uses a fresh Google sign-in to prove that the user controls the
  /// email on this account. The ID token is sent once and never stored.
  Future<void> _verifyEmail() async {
    if (_isVerifyingEmail) return;

    final messenger = ScaffoldMessenger.of(context);

    setState(() => _isVerifyingEmail = true);

    var ok = false;
    String message;

    try {
      final google = await GoogleDriveService.instance.signInIdToken();
      final result = await ApiService.verifyEmailResult(google.idToken);
      ok = result.isSuccess;
      message = ok
          ? 'Email verified.'
          : (result.failure?.message ??
              'Could not verify the email. Try again.');
    } on GoogleDriveException catch (e) {
      message =
          e.cancelled ? 'Cancelled. Your email was not verified.' : e.message;
    }

    if (!mounted) return;

    setState(() => _isVerifyingEmail = false);

    if (ok) {
      AppSnackBar.success(messenger, message);
      _loadProfile();
    } else {
      AppSnackBar.error(messenger, message);
    }
  }

  // ------------------------------------------------------------
  // DELETE ACCOUNT
  // ------------------------------------------------------------

  /// Shows confirmation dialog and deletes the account if confirmed.
  Future<void> _showDeleteAccountDialog() async {
    final shouldDelete = await showDialog<bool>(
      context: context,
      builder: (context) => const DeleteAccountDialog(),
    );

    if (shouldDelete != true || !mounted) return;

    setState(() => _isDeletingAccount = true);

    final result = await deleteAccountAndClearTransferHistory(
      getAccountId: ApiService.currentAccountId,
      deleteAccount: OnlineService.deleteAccount,
    );

    if (!mounted) {
      setState(() => _isDeletingAccount = false);
      return;
    }

    setState(() => _isDeletingAccount = false);

    final messenger = ScaffoldMessenger.of(context);
    if (result) {
      AppSnackBar.success(
          messenger, 'Your account has been permanently deleted.');
      _loadProfile();
    } else {
      AppSnackBar.error(
          messenger, 'Could not delete your account. Please try again.');
    }
  }

  Widget _buildEmailVerificationTile(bool isVerified) {
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.md),
      child: Material(
        color: AppColors.surface,
        clipBehavior: Clip.hardEdge,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          side: BorderSide(color: AppColors.divider),
        ),
        child: ListTile(
          leading: Icon(
            isVerified ? LucideIcons.badgeCheck : LucideIcons.mailCheck,
            color: isVerified ? AppColors.success : AppColors.accent,
          ),
          title: Text(
            isVerified ? 'Email verified' : 'Verify email address',
            style: const TextStyle(color: AppColors.textPrimary),
          ),
          subtitle: Text(
            isVerified
                ? 'Your account email has been confirmed.'
                : 'Confirm your account email with Google.',
            style:
                const TextStyle(color: AppColors.textSecondary, fontSize: 12),
          ),
          trailing: isVerified
              ? const Icon(LucideIcons.check, color: AppColors.success)
              : _isVerifyingEmail
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: AppColors.accent,
                      ),
                    )
                  : const Icon(
                      LucideIcons.chevronRight,
                      color: AppColors.textSecondary,
                    ),
          onTap: isVerified || _isVerifyingEmail ? null : _verifyEmail,
        ),
      ),
    );
  }

  Widget _buildSetPasswordTile() {
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.md),
      child: Material(
        color: AppColors.surface,
        clipBehavior: Clip.hardEdge,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          side: BorderSide(color: AppColors.divider),
        ),
        child: ListTile(
          leading: const Icon(LucideIcons.keyRound, color: AppColors.accent),
          title: const Text(
            'Set a password',
            style: TextStyle(color: AppColors.textPrimary),
          ),
          subtitle: const Text(
            'You sign in with Google. Add a password to also sign in with '
            'your email.',
            style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
          ),
          trailing: _isSettingPassword
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: AppColors.accent,
                  ),
                )
              : const Icon(LucideIcons.chevronRight,
                  color: AppColors.textSecondary),
          onTap: _isSettingPassword ? null : _setPassword,
        ),
      ),
    );
  }

  Widget _buildChangePasswordTile() {
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.md),
      child: Material(
        color: AppColors.surface,
        clipBehavior: Clip.hardEdge,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          side: BorderSide(color: AppColors.divider),
        ),
        child: ListTile(
          leading: const Icon(LucideIcons.keyRound, color: AppColors.accent),
          title: const Text(
            'Change password',
            style: TextStyle(color: AppColors.textPrimary),
          ),
          subtitle: const Text(
            'You sign in with a password. Other sessions are signed out '
            'when you change it.',
            style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
          ),
          trailing: _isChangingPassword
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: AppColors.accent,
                  ),
                )
              : const Icon(LucideIcons.chevronRight,
                  color: AppColors.textSecondary),
          onTap: _isChangingPassword ? null : _changePassword,
        ),
      ),
    );
  }

  /// Reads the plan name out of the subscription payload.
  ///
  /// The Online Backend returns the key `plan` (its "no subscription"
  /// branch returns {"plan": "Locked", ...}), while this screen only
  /// ever read `plan_name` - so a real subscriber could be shown
  /// "FREE". Both keys are accepted so the badge is correct whichever
  /// branch answered.
  String _planLabel(dynamic sub) {
    if (sub is Map) {
      // The backend reports the Premium access tier during a trial;
      // is_trial keeps the badge honest about why access is active.
      if (sub['is_trial'] == true) {
        return 'Premium (Trial)';
      }

      final plan = sub['plan'] ?? sub['plan_name'];

      if (plan != null && plan.toString().trim().isNotEmpty) {
        return plan.toString();
      }
    }

    return 'Locked';
  }

  void _showLoginDialog() {
    final emailController = TextEditingController();
    final passwordController = TextEditingController();
    bool isRegister = false;
    bool isSubmitting = false;

    final messenger = ScaffoldMessenger.of(context);

    showDialog(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (dialogContext, setDialogState) {
            return AlertDialog(
              backgroundColor: AppColors.surface,
              title: Text(
                isRegister ? 'Register Account' : 'Log In to My Cloud',
                style: const TextStyle(
                    color: AppColors.textPrimary, fontWeight: FontWeight.bold),
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: emailController,
                      style: const TextStyle(color: AppColors.textPrimary),
                      decoration: const InputDecoration(
                        labelText: 'Email',
                        labelStyle: TextStyle(color: AppColors.textSecondary),
                      ),
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    TextField(
                      controller: passwordController,
                      obscureText: true,
                      style: const TextStyle(color: AppColors.textPrimary),
                      decoration: const InputDecoration(
                        labelText: 'Password',
                        labelStyle: TextStyle(color: AppColors.textSecondary),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    setDialogState(() => isRegister = !isRegister);
                  },
                  child: Text(
                    isRegister
                        ? 'Already have an account? Login'
                        : 'Need an account? Register',
                    style:
                        const TextStyle(color: AppColors.accent, fontSize: 12),
                  ),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.accent,
                    foregroundColor: Colors.black,
                  ),
                  onPressed: isSubmitting
                      ? null
                      : () async {
                          // Captured BEFORE the await. Using
                          // Navigator.of(dialogContext) afterwards reaches
                          // across an async gap into a context that may
                          // already be gone (user dismissed the dialog, or
                          // the route was popped while the request ran).
                          final navigator = Navigator.of(dialogContext);

                          setDialogState(() => isSubmitting = true);
                          final email = emailController.text.trim();
                          final pwd = passwordController.text.trim();

                          if (email.isEmpty || pwd.isEmpty) {
                            setDialogState(() => isSubmitting = false);
                            return;
                          }

                          // D06 (Batch 4b): typed sign-in, so a failure
                          // shows the real reason.
                          final authResult = isRegister
                              ? await ApiService.registerResult(
                                  email, email.split('@')[0], pwd)
                              : await ApiService.loginResult(email, pwd);

                          navigator.pop();

                          if (authResult.isSuccess) {
                            _loadProfile();
                            AppSnackBar.success(
                              messenger,
                              isRegister
                                  ? 'Account created!'
                                  : 'Logged in successfully!',
                            );
                          } else {
                            AppSnackBar.error(
                              messenger,
                              authResult.failure?.message ??
                                  'Sign-in failed. Please try again.',
                            );
                          }
                        },
                  child: isSubmitting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.black),
                        )
                      : Text(isRegister ? 'Register' : 'Login'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  /// Shown only when the laptop has been removed from the account and
  /// refused re-registration. Offers the one action that fixes it.
  Widget _buildReactivationCard() {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: AppSpacing.lg),
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.accent, width: 2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(LucideIcons.triangleAlert, color: AppColors.accent),
              const SizedBox(width: AppSpacing.sm),
              const Text(
                'Laptop removed from your account',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontWeight: FontWeight.bold,
                  fontSize: 14,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          const Text(
            'This laptop was removed from your account, so it can no '
            'longer connect. Reactivate it to restore access.',
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
              height: 1.4,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.accent,
                foregroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppRadius.md),
                ),
              ),
              onPressed: _isReactivating ? null : _reactivateLaptop,
              child: _isReactivating
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.black,
                      ),
                    )
                  : const Text(
                      'Reactivate this laptop',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final user = _profile?['user'];
    final sub = _profile?['subscription'];
    final planName = _planLabel(sub);

    // Read at build time, not once in a field initialiser. The address
    // changes when the laptop is rediscovered on the LAN or the app
    // switches to remote access; a field captured in initState showed
    // the startup default forever.
    final serverIp = ApiService.baseUrl;

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.background,
        elevation: 0,
        title: const Text('Settings'),
      ),
      body: _isLoading
          // No-flash contract: quick loads show nothing at all, so a
          // fast settings load never flickers.
          ? const Center(child: DelayedSpinner())
          : ListView(
              padding: EdgeInsets.fromLTRB(
                AppSpacing.xl,
                AppSpacing.xl,
                AppSpacing.xl,
                AppSpacing.xl + AppTokens.floatingCapsuleHeight,
              ),
              children: [
                // Reactivation prompt (only when the laptop was removed)
                if (_reactivationRequired) _buildReactivationCard(),

                // Why the account could not be loaded (D06)
                if (_profileError != null) _buildProfileErrorCard(),

                // Profile & Subscription Card
                Container(
                  padding: const EdgeInsets.all(AppSpacing.lg),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(AppRadius.lg),
                    border: Border.all(color: AppColors.divider),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Row(
                              children: [
                                const CircleAvatar(
                                  backgroundColor: AppColors.accent,
                                  radius: 20,
                                  child: Icon(LucideIcons.user,
                                      color: Colors.black),
                                ),
                                const SizedBox(width: AppSpacing.md),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        user?['username']
                                                ?.toString()
                                                .toUpperCase() ??
                                            'NOT LOGGED IN',
                                        style: const TextStyle(
                                          color: AppColors.textPrimary,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 15,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      Text(
                                        user?['email'] ??
                                            'Tap to log in or register',
                                        style: const TextStyle(
                                          color: AppColors.textSecondary,
                                          fontSize: 12,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: AppColors.accent.withAlpha(40),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              planName.toUpperCase(),
                              style: const TextStyle(
                                color: AppColors.accent,
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          )
                        ],
                      ),
                      const SizedBox(height: AppSpacing.md),
                      const Divider(color: AppColors.divider),
                      const SizedBox(height: AppSpacing.sm),
                      Wrap(
                        spacing: AppSpacing.sm,
                        runSpacing: AppSpacing.sm,
                        alignment: WrapAlignment.start,
                        children: [
                          if (user == null)
                            TextButton.icon(
                              onPressed: _showLoginDialog,
                              icon: const Icon(LucideIcons.logIn,
                                  color: AppColors.accent, size: 18),
                              label: const Text('Log In / Register',
                                  style: TextStyle(color: AppColors.accent)),
                            )
                          else
                            TextButton.icon(
                              onPressed: () async {
                                await OnlineService.logout();

                                if (!mounted) return;

                                _loadProfile();
                              },
                              icon: const Icon(LucideIcons.logOut,
                                  color: Colors.redAccent, size: 18),
                              label: const Text('Log Out',
                                  style: TextStyle(color: Colors.redAccent)),
                            ),
                          ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              foregroundColor: AppColors.textPrimary,
                            ),
                            onPressed: () {
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                    builder: (_) => const SubscriptionScreen()),
                              );
                            },
                            child: const Text('Manage Plan'),
                          ),
                          if (user != null)
                            TextButton.icon(
                              onPressed: _isDeletingAccount
                                  ? null
                                  : _showDeleteAccountDialog,
                              icon: const Icon(LucideIcons.trash2,
                                  color: Colors.redAccent, size: 18),
                              label: const Text('Delete Account',
                                  style: TextStyle(color: Colors.redAccent)),
                            ),
                        ],
                      )
                    ],
                  ),
                ),
                if (user != null)
                  _buildEmailVerificationTile(
                    user['email_verified'] == true,
                  ),
                // F7: only for accounts that sign in with Google alone.
                if (user != null && _authMethods?['has_password'] == false)
                  _buildSetPasswordTile(),
                // STAGE6 Option D: only for accounts that have a password.
                if (user != null && _authMethods?['has_password'] == true)
                  _buildChangePasswordTile(),
                const SizedBox(height: AppSpacing.xxl),

                ListTile(
                  leading:
                      const Icon(LucideIcons.bell, color: AppColors.accent),
                  title: const Text('Notifications'),
                  subtitle: const Text(
                      'Transfer completion and laptop connection alerts'),
                  trailing: const Icon(LucideIcons.chevronRight,
                      color: AppColors.textSecondary),
                  onTap: () {
                    Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const NotificationSettingsScreen(),
                    ));
                  },
                ),
                const SizedBox(height: AppSpacing.md),

                // Server Configuration Section
                const Text(
                  'Local Server Connection',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                Material(
                  color: AppColors.surface,
                  clipBehavior: Clip.hardEdge,
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(AppRadius.lg),
                    side: BorderSide(color: AppColors.divider),
                  ),
                  child: ListTile(
                    leading:
                        const Icon(LucideIcons.server, color: AppColors.accent),
                    title: const Text('Local Server Address',
                        style: TextStyle(color: AppColors.textPrimary)),
                    subtitle: Text(serverIp,
                        style: const TextStyle(
                            color: AppColors.textSecondary, fontSize: 12)),
                  ),
                ),
                ListTile(
                  leading: const Icon(
                    LucideIcons.folderKey,
                    color: AppColors.accent,
                  ),
                  title: const Text(
                    'Allowed Folders',
                    style: TextStyle(color: AppColors.textPrimary),
                  ),
                  subtitle: const Text(
                    'Choose which laptop folders My Cloud can access',
                    style: TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 12,
                    ),
                  ),
                  trailing: const Icon(
                    LucideIcons.chevronRight,
                    color: AppColors.textSecondary,
                  ),
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const AllowedFoldersScreen(),
                      ),
                    );
                  },
                ),
                // Where finished downloads are written on this phone.
                ListTile(
                  leading: const Icon(
                    LucideIcons.folderDown,
                    color: AppColors.accent,
                  ),
                  title: const Text(
                    'Download location',
                    style: TextStyle(color: AppColors.textPrimary),
                  ),
                  subtitle: Text(
                    _downloadLocation == null
                        ? 'Downloads stay in the app. Tap to choose a folder.'
                        : 'Downloads go to ${_downloadLocation!.name}',
                    style: const TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 12,
                    ),
                  ),
                  trailing: _isChoosingDownloadFolder
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: AppColors.accent,
                          ),
                        )
                      : const Icon(
                          LucideIcons.chevronRight,
                          color: AppColors.textSecondary,
                        ),
                  onTap:
                      _isChoosingDownloadFolder ? null : _chooseDownloadFolder,
                ),
                ListTile(
                  leading: const Icon(
                    LucideIcons.monitorSmartphone,
                    color: AppColors.accent,
                  ),
                  title: const Text(
                    'Devices',
                    style: TextStyle(color: AppColors.textPrimary),
                  ),
                  subtitle: const Text(
                    'View and revoke laptops and phones registered to your account',
                    style: TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 12,
                    ),
                  ),
                  trailing: const Icon(
                    LucideIcons.chevronRight,
                    color: AppColors.textSecondary,
                  ),
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const DevicesScreen(),
                      ),
                    );
                  },
                ),
                // F10 Phase 3.
                ListTile(
                  leading: const Icon(
                    LucideIcons.cloud,
                    color: AppColors.accent,
                  ),
                  title: const Text(
                    'Connected accounts',
                    style: TextStyle(color: AppColors.textPrimary),
                  ),
                  subtitle: const Text(
                    'Google Drive and OneDrive for cloud saves',
                    style: TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 12,
                    ),
                  ),
                  trailing: const Icon(
                    LucideIcons.chevronRight,
                    color: AppColors.textSecondary,
                  ),
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const ConnectedAccountsScreen(),
                      ),
                    );
                  },
                ),
                // Device pairing: manual entry point, independent of the pairing banner.
                ListTile(
                  leading:
                      const Icon(LucideIcons.link, color: AppColors.accent),
                  title: const Text(
                    'Pair a Device',
                    style: TextStyle(color: AppColors.textPrimary),
                  ),
                  subtitle: const Text(
                    'Pair or reconnect your phone to a laptop.',
                    style:
                        TextStyle(color: AppColors.textSecondary, fontSize: 12),
                  ),
                  trailing: const Icon(LucideIcons.chevronRight,
                      color: AppColors.textSecondary),
                  onTap: () {
                    Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const PairDeviceScreen(),
                    ));
                  },
                ),
                const SizedBox(height: AppSpacing.md),

                // Terms of Service & Privacy Policy
                ListTile(
                  leading:
                      const Icon(LucideIcons.fileText, color: AppColors.accent),
                  title: const Text(
                    'Terms of Service & Privacy Policy',
                    style: TextStyle(color: AppColors.textPrimary),
                  ),
                  subtitle: const Text(
                    'View J-Cloud legal documents on the official website.',
                    style:
                        TextStyle(color: AppColors.textSecondary, fontSize: 12),
                  ),
                  trailing: const Icon(LucideIcons.chevronRight,
                      color: AppColors.textSecondary),
                  onTap: () async {
                    final messenger = ScaffoldMessenger.of(context);
                    final uri =
                        Uri.parse('https://jcloudweb.jtechcloud.workers.dev');
                    try {
                      if (await canLaunchUrl(uri)) {
                        await launchUrl(uri,
                            mode: LaunchMode.externalApplication);
                      } else {
                        AppSnackBar.error(
                          messenger,
                          'Could not open the J-Cloud website. Try again later.',
                        );
                      }
                    } catch (_) {
                      AppSnackBar.error(
                        messenger,
                        'Could not open the J-Cloud website. Try again later.',
                      );
                    }
                  },
                ),
                const SizedBox(height: AppSpacing.md),

                // Download Windows Server
                ListTile(
                  leading:
                      const Icon(LucideIcons.download, color: AppColors.accent),
                  title: const Text(
                    'Download Windows Server',
                    style: TextStyle(color: AppColors.textPrimary),
                  ),
                  subtitle: const Text(
                    'Download the J-Cloud laptop server for Windows.',
                    style:
                        TextStyle(color: AppColors.textSecondary, fontSize: 12),
                  ),
                  trailing: const Icon(LucideIcons.chevronRight,
                      color: AppColors.textSecondary),
                  onTap: () async {
                    final messenger = ScaffoldMessenger.of(context);
                    final uri = Uri.parse(
                      'https://jcloudweb.jtechcloud.workers.dev/download',
                    );
                    try {
                      if (await canLaunchUrl(uri)) {
                        await launchUrl(uri,
                            mode: LaunchMode.externalApplication);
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
                  },
                ),
                const SizedBox(height: AppSpacing.xxl),

                // Phase 1 Android update system (sideload builds).
                const Text(
                  'App update',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                AppUpdateCard(activeTab: widget.activeTab),
                const SizedBox(height: AppSpacing.xxl),

                // F6: lid choice and Wake-on-LAN.
                const SizedBox(height: AppSpacing.xxl),
                const _LaptopPowerSection(),
                const SizedBox(height: AppSpacing.xxl),
                const Text(
                  'Laptop server',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                const RestartLaptopServerTile(),
              ],
            ),
    );
  }
}

/// F7. Asks for a new password twice. Returns it, or null.
class _SetPasswordDialog extends StatefulWidget {
  const _SetPasswordDialog();

  @override
  State<_SetPasswordDialog> createState() => _SetPasswordDialogState();
}

class _SetPasswordDialogState extends State<_SetPasswordDialog> {
  final _passCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _passCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final password = _passCtrl.text.trim();
    String? error;

    if (password.length < 8) {
      error = 'Use at least 8 characters.';
    } else if (password.length > 128) {
      error = 'Use at most 128 characters.';
    } else if (password != _confirmCtrl.text.trim()) {
      error = 'The two passwords do not match.';
    }

    if (error != null) {
      setState(() => _error = error);
      return;
    }

    Navigator.of(context).pop(password);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppColors.surface,
      title: const Text(
        'Set a password',
        style: TextStyle(
          color: AppColors.textPrimary,
          fontWeight: FontWeight.bold,
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'After this, Google will ask you to confirm your account.',
              style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
            ),
            const SizedBox(height: AppSpacing.sm),
            TextField(
              controller: _passCtrl,
              obscureText: true,
              autofocus: true,
              style: const TextStyle(color: AppColors.textPrimary),
              decoration: const InputDecoration(
                labelText: 'New password (8+ characters)',
                labelStyle: TextStyle(color: AppColors.textSecondary),
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            TextField(
              controller: _confirmCtrl,
              obscureText: true,
              onSubmitted: (_) => _submit(),
              style: const TextStyle(color: AppColors.textPrimary),
              decoration: const InputDecoration(
                labelText: 'Repeat password',
                labelStyle: TextStyle(color: AppColors.textSecondary),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: AppSpacing.sm),
              Text(
                _error!,
                style: const TextStyle(color: AppColors.danger, fontSize: 12),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.accent,
            foregroundColor: Colors.black,
          ),
          onPressed: _submit,
          child: const Text('Continue'),
        ),
      ],
    );
  }
}

/// STAGE6 Option D. Current + new password, with a confirm field.
class _ChangePasswordDialog extends StatefulWidget {
  const _ChangePasswordDialog();

  @override
  State<_ChangePasswordDialog> createState() => _ChangePasswordDialogState();
}

class _ChangePasswordDialogState extends State<_ChangePasswordDialog> {
  final _currentCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _currentCtrl.dispose();
    _passCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final current = _currentCtrl.text;
    final password = _passCtrl.text.trim();
    String? error;

    if (current.isEmpty) {
      error = 'Enter your current password.';
    } else if (password.length < 8) {
      error = 'Use at least 8 characters.';
    } else if (password.length > 128) {
      error = 'Use at most 128 characters.';
    } else if (password != _confirmCtrl.text.trim()) {
      error = 'The two passwords do not match.';
    }

    if (error != null) {
      setState(() => _error = error);
      return;
    }

    Navigator.of(context).pop({'current': current, 'new': password});
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppColors.surface,
      title: const Text(
        'Change password',
        style: TextStyle(
          color: AppColors.textPrimary,
          fontWeight: FontWeight.bold,
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Other sessions will be signed out; this phone stays signed in.',
              style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
            ),
            const SizedBox(height: AppSpacing.sm),
            TextField(
              controller: _currentCtrl,
              obscureText: true,
              autofocus: true,
              style: const TextStyle(color: AppColors.textPrimary),
              decoration: const InputDecoration(
                labelText: 'Current password',
                labelStyle: TextStyle(color: AppColors.textSecondary),
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            TextField(
              controller: _passCtrl,
              obscureText: true,
              style: const TextStyle(color: AppColors.textPrimary),
              decoration: const InputDecoration(
                labelText: 'New password (8+ characters)',
                labelStyle: TextStyle(color: AppColors.textSecondary),
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            TextField(
              controller: _confirmCtrl,
              obscureText: true,
              onSubmitted: (_) => _submit(),
              style: const TextStyle(color: AppColors.textPrimary),
              decoration: const InputDecoration(
                labelText: 'Repeat new password',
                labelStyle: TextStyle(color: AppColors.textSecondary),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: AppSpacing.sm),
              Text(
                _error!,
                style: const TextStyle(color: AppColors.danger, fontSize: 12),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.accent,
            foregroundColor: Colors.black,
          ),
          onPressed: _submit,
          child: const Text('Change'),
        ),
      ],
    );
  }
}

/// F6. Lid close action and Wake-on-LAN status for the paired laptop.
class _LaptopPowerSection extends StatefulWidget {
  const _LaptopPowerSection();

  @override
  State<_LaptopPowerSection> createState() => _LaptopPowerSectionState();
}

class _LaptopPowerSectionState extends State<_LaptopPowerSection> {
  bool _loading = true;
  bool _saving = false;
  String? _error;
  Map<String, dynamic>? _lid;
  Map<String, dynamic>? _wake;

  static const Map<String, String> _lidTitles = <String, String>{
    'windows_default': 'Windows default',
    'plugged_in': 'Keep running when plugged in',
    'always': 'Keep running always',
  };

  static const Map<String, String> _lidDetails = <String, String>{
    'windows_default': 'Closing the lid does what Windows had before.',
    'plugged_in': 'Closing the lid keeps My Cloud running while charging. '
        'On battery, Windows decides.',
    'always': 'Closing the lid keeps My Cloud running, even on battery. '
        'Uses more battery. Do not put the laptop in a bag while on.',
  };

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool refresh = false}) async {
    setState(() {
      _loading = true;
      _error = null;
    });

    final result = await ApiService.fetchPowerSettingsResult(refresh: refresh);

    if (!mounted) return;

    setState(() {
      _loading = false;

      if (result.isSuccess) {
        final data = result.data!;
        _lid = data['lid'] is Map<String, dynamic>
            ? data['lid'] as Map<String, dynamic>
            : null;
        _wake = data['wake'] is Map<String, dynamic>
            ? data['wake'] as Map<String, dynamic>
            : null;
      } else {
        _error = result.failure!.message;
      }
    });
  }

  Future<void> _chooseLidMode() async {
    final current = _lid?['mode']?.toString() ?? 'windows_default';

    final picked = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        backgroundColor: AppColors.surface,
        title: const Text(
          'When the lid is closed',
          style: TextStyle(color: AppColors.textPrimary),
        ),
        children: [
          for (final mode in ApiService.lidModes)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(mode),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    mode == current
                        ? LucideIcons.circleDot
                        : LucideIcons.circle,
                    color: AppColors.accent,
                    size: 20,
                  ),
                  const SizedBox(width: AppSpacing.md),
                  Flexible(
                    fit: FlexFit.loose,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _lidTitles[mode]!,
                          style: const TextStyle(
                            color: AppColors.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _lidDetails[mode]!,
                          style: const TextStyle(
                            color: AppColors.textSecondary,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );

    if (picked == null || picked == current || !mounted) return;

    setState(() => _saving = true);

    final result = await ApiService.setLidModeResult(picked);

    if (!mounted) return;

    setState(() {
      _saving = false;

      if (result.isSuccess) {
        _lid = result.data;
      }
    });

    final messenger = ScaffoldMessenger.of(context);
    if (result.isSuccess) {
      AppSnackBar.success(messenger, 'Saved: ${_lidTitles[picked]}.');
    } else {
      AppSnackBar.error(messenger, result.failure!.message);
    }
  }

  String _wakeText() {
    final wake = _wake;

    if (wake == null) return 'Could not check. Tap Check again.';

    final status = wake['status']?.toString();
    final reason = wake['reason']?.toString();
    final device = wake['device']?.toString() ?? 'your network card';

    if (status == 'ready') {
      return 'Ready. When the laptop is asleep, use Wake laptop on Home. '
          'Your phone must be on the same Wi-Fi.';
    }

    if (status == 'not_allowed' && reason == 'magic_packet_off') {
      return 'Turned off in Windows. On the laptop open Device Manager > '
          'Network adapters > $device > Advanced, and set '
          '"Wake on Magic Packet" to Enabled.';
    }

    if (status == 'not_allowed') {
      return 'Turned off in Windows. On the laptop open Device Manager > '
          'Network adapters > $device > Power Management, and tick '
          '"Allow this device to wake the computer".';
    }

    if (status == 'unknown' || reason == 'check_failed') {
      return 'Could not check. Tap Check again.';
    }

    return ApiService.wakeNotSupportedMessage;
  }

  Widget _card(Widget child) {
    return Material(
      color: AppColors.surface,
      clipBehavior: Clip.hardEdge,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.lg),
        side: BorderSide(color: AppColors.divider),
      ),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[
      const Text(
        'Laptop power',
        style: TextStyle(
          color: AppColors.textPrimary,
          fontWeight: FontWeight.bold,
          fontSize: 14,
        ),
      ),
      const SizedBox(height: AppSpacing.md),
    ];

    if (_loading) {
      children.add(
        _card(
          const Padding(
            padding: EdgeInsets.all(AppSpacing.lg),
            child: Center(child: DelayedSpinner()),
          ),
        ),
      );
    } else if (_error != null) {
      children.add(
        _card(
          ListTile(
            leading:
                const Icon(LucideIcons.power, color: AppColors.textSecondary),
            title: Text(
              _error!,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 13,
              ),
            ),
            trailing: IconButton(
              icon: const Icon(LucideIcons.refreshCw, color: AppColors.accent),
              onPressed: () => _load(refresh: true),
            ),
          ),
        ),
      );
    } else {
      final lidSupported = _lid?['supported'] == true;
      final lidStatus = _lid?['status']?.toString();
      final lidReason = _lid?['reason']?.toString();
      final lidCheckFailed =
          lidStatus == 'unknown' || lidReason == 'check_failed';
      final mode = _lid?['mode']?.toString() ?? 'windows_default';
      final lidSubtitle = lidSupported
          ? (_lidTitles[mode] ?? _lidTitles['windows_default']!)
          : (lidCheckFailed
              ? 'Could not check. Tap Check again.'
              : 'Your laptop does not let My Cloud change this.');

      children.add(
        _card(
          ListTile(
            leading: const Icon(LucideIcons.laptop, color: AppColors.accent),
            title: const Text(
              'When the lid is closed',
              style: TextStyle(color: AppColors.textPrimary),
            ),
            subtitle: Text(
              lidSubtitle,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
              ),
            ),
            trailing: _saving
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: AppColors.accent,
                    ),
                  )
                : (lidSupported
                    ? const Icon(LucideIcons.chevronRight,
                        color: AppColors.textSecondary)
                    : null),
            onTap: (lidSupported && !_saving) ? _chooseLidMode : null,
          ),
        ),
      );

      children.add(const SizedBox(height: AppSpacing.sm));

      children.add(
        _card(
          ListTile(
            leading: const Icon(LucideIcons.radio, color: AppColors.accent),
            title: const Text(
              'Wake laptop over Wi-Fi',
              style: TextStyle(color: AppColors.textPrimary),
            ),
            subtitle: Text(
              _wakeText(),
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
              ),
            ),
            trailing: IconButton(
              icon: const Icon(LucideIcons.refreshCw,
                  color: AppColors.textSecondary),
              tooltip: 'Check again',
              onPressed: () => _load(refresh: true),
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }
}
