// lib/screens/connection_screen.dart
import 'package:flutter/material.dart';
import 'package:my_cloud_app/screens/root_shell.dart';
import '../services/api_service.dart';
import 'pairing_screen.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../widgets/delayed_spinner.dart';
import 'login_screen.dart';
import '../utils/app_log.dart';

class ConnectionScreen extends StatefulWidget {
  const ConnectionScreen({super.key});

  @override
  State<ConnectionScreen> createState() => _ConnectionScreenState();
}

/// Distinct UI states surfaced on the connection screen so the user can
/// tell whether the laptop is unreachable (connection failed), not yet
/// paired (pairing invalidated), or temporarily unverifiable (verification
/// failed due to a timeout or network error — not proof that pairing was lost).
enum _ConnectionState {
  checking,
  connected,
  connectionFailed,
  pairingInvalidated,
  verificationFailed,
}

class _ConnectionScreenState extends State<ConnectionScreen> {
  _ConnectionState _state = _ConnectionState.checking;

  @override
  void initState() {
    super.initState();

    _connectAutomatically();
  }

  Future<void> _connectAutomatically() async {
    AppLog.d('ConnectionScreen', '_connectAutomatically started');

    setState(() {
      _state = _ConnectionState.checking;
    });

    // ------------------------------------------------------------
    // A1: ACCOUNT FIRST.
    //
    // The account/subscription lives on the Online Backend, which is
    // independent of the laptop. Check it BEFORE reaching for the
    // laptop, so account and billing stay reachable even when the
    // laptop is off.
    // ------------------------------------------------------------

    AppLog.d('ConnectionScreen', 'Checking saved online session…');

    final onlineSession = await ApiService.fetchSubscriptionStatus();

    if (!mounted) return;

    // D07a: null means either "signed out" or "could not reach the
    // online service". Only the first goes to login. During an
    // outage a signed-in user continues on their saved plan, and
    // RootShell shows the "service unreachable" banner.
    final onlineUnreachable = onlineSession == null &&
        ApiService.lastOnlineCheck == 'unreachable' &&
        ApiService.hasOnlineToken;

    if (onlineSession == null && !onlineUnreachable) {
      // Not signed in — the account is the blocker, not the laptop.
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => const LoginScreen(),
        ),
      );

      return;
    }

    // Signed in: the subscription is now refreshed (fetchSubscriptionStatus
    // above), so any remote decision uses the current plan.

    // ------------------------------------------------------------
    // A1: NOW FIND THE LAPTOP.
    // ------------------------------------------------------------

    await ApiService.resolveActiveUrl();

    if (!mounted) return;

    AppLog.d('ConnectionScreen', 'Checking saved local session…');

    // F5: an authenticated /api/v1/system/info probe cannot succeed
    // while offline, so do not spend its (bounded) timeout there. The
    // pair prompt still shows; it is a UX hint, never an authority -
    // the laptop itself keeps enforcing its own authorization.
    final paired =
        !ApiService.isOffline && await ApiService.hasValidLocalSession();

    if (!mounted) return;

    if (ApiService.isOffline) {
      // Laptop is unreachable — connection failed, not a pairing problem.
      setState(() {
        _state = _ConnectionState.connectionFailed;
      });
      return;
    }

    if (!paired) {
      // Laptop is reachable. Distinguish "genuinely not paired" from
      // "temporarily unable to verify" so a timeout or network hiccup
      // is never mistaken for a lost pairing.
      if (ApiService.lastLocalSessionCheckTemporary) {
        setState(() {
          _state = _ConnectionState.verificationFailed;
        });
        return;
      }

      // Laptop is reachable but this phone is not paired with it —
      // pairing is invalidated or never established.
      setState(() {
        _state = _ConnectionState.pairingInvalidated;
      });
      return;
    }

    // Laptop reachable and paired — continue into the app.
    setState(() {
      _state = _ConnectionState.connected;
    });

    if (!mounted) return;

    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => const RootShell(),
      ),
    );
  }

  /// Re-runs the automatic connection flow (used by "Try Again").
  Future<void> _retryConnection() async {
    await _connectAutomatically();
  }

  /// Opens the pairing screen so the user can pair or re-pair manually.
  void _openPairing() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => const PairDeviceScreen(),
      ),
    );
  }

  /// Continues into the app without pairing, with the pair prompt shown.
  void _continueWithoutPairing() {
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => const RootShell(showPairPrompt: true),
      ),
    );
  }

  Widget _buildStateContent() {
    switch (_state) {
      case _ConnectionState.checking:
        return _buildChecking();
      case _ConnectionState.connected:
        return _buildConnected();
      case _ConnectionState.connectionFailed:
        return _buildConnectionFailed();
      case _ConnectionState.pairingInvalidated:
        return _buildPairingInvalidated();
      case _ConnectionState.verificationFailed:
        return _buildVerificationFailed();
    }
  }

  Widget _buildChecking() {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const DelayedSpinner(),
        const SizedBox(height: AppSpacing.lg),
        Text(
          'Connecting to your laptop...',
          style: Theme.of(context).textTheme.bodyMedium,
          textAlign: TextAlign.center,
        ),
      ],
    );
  }

  Widget _buildConnected() {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const Icon(
          Icons.check_circle,
          color: AppColors.success,
          size: 64,
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          'Connected',
          style: Theme.of(context).textTheme.headlineMedium,
          textAlign: TextAlign.center,
        ),
      ],
    );
  }

  Widget _buildConnectionFailed() {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const Icon(
          Icons.wifi_off,
          color: AppColors.danger,
          size: 64,
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          'Could not connect to your laptop',
          style: Theme.of(context).textTheme.headlineMedium,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AppSpacing.sm),
        Text(
          'Your laptop is offline or not on this network.',
          style: const TextStyle(
            color: AppColors.textSecondary,
            fontSize: 14,
          ),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AppSpacing.lg),
        // Primary action: retry the connection flow.
        SizedBox(
          width: double.infinity,
          height: 52,
          child: ElevatedButton(
            onPressed: _retryConnection,
            child: const Text('Try Again'),
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        // Secondary action: pair anyway — the pairing screen performs its
        // own discovery, so it can find a laptop on a different network.
        SizedBox(
          width: double.infinity,
          height: 52,
          child: OutlinedButton(
            onPressed: _openPairing,
            style: OutlinedButton.styleFrom(
              foregroundColor: AppColors.accent,
              side: const BorderSide(color: AppColors.accent),
            ),
            child: const Text('Pair anyway'),
          ),
        ),
      ],
    );
  }

  Widget _buildPairingInvalidated() {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const Icon(
          Icons.link,
          color: AppColors.accent,
          size: 64,
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          'Pair your laptop',
          style: Theme.of(context).textTheme.headlineMedium,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AppSpacing.sm),
        Text(
          'This phone is not paired with a laptop yet. '
          'Pair it to access your files.',
          style: const TextStyle(
            color: AppColors.textSecondary,
            fontSize: 14,
          ),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AppSpacing.lg),
        // Primary action: open the pairing screen.
        SizedBox(
          width: double.infinity,
          height: 52,
          child: ElevatedButton(
            onPressed: _openPairing,
            child: const Text('Pair now'),
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        // Secondary action: continue without pairing — account and
        // subscription screens stay reachable via RootShell's pair prompt.
        SizedBox(
          width: double.infinity,
          height: 52,
          child: OutlinedButton(
            onPressed: _continueWithoutPairing,
            style: OutlinedButton.styleFrom(
              foregroundColor: AppColors.accent,
              side: const BorderSide(color: AppColors.accent),
            ),
            child: const Text('Continue without pairing'),
          ),
        ),
      ],
    );
  }

  /// The laptop is reachable but a temporary network problem prevented
  // verifying the existing pairing. This is NOT proof that pairing was
  // lost — the saved laptop session and address are still intact.
  Widget _buildVerificationFailed() {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const Icon(
          Icons.wifi,
          color: AppColors.warning,
          size: 64,
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          'Could not verify your laptop',
          style: Theme.of(context).textTheme.headlineMedium,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AppSpacing.sm),
        Text(
          'Your saved pairing is still on this phone, but the laptop could '
          'not be reached right now. Try again when you are back on the '
          'same network.',
          style: const TextStyle(
            color: AppColors.textSecondary,
            fontSize: 14,
          ),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AppSpacing.lg),
        SizedBox(
          width: double.infinity,
          height: 52,
          child: ElevatedButton(
            onPressed: _retryConnection,
            child: const Text('Try Again'),
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        SizedBox(
          width: double.infinity,
          height: 52,
          child: OutlinedButton(
            onPressed: _openPairing,
            style: OutlinedButton.styleFrom(
              foregroundColor: AppColors.accent,
              side: const BorderSide(color: AppColors.accent),
            ),
            child: const Text('Pair again'),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xxl,
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  'J-Cloud',
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: AppSpacing.md),
                _buildStateContent(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
