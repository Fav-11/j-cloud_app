// lib/screens/connection_screen.dart
import 'package:flutter/material.dart';
import 'package:my_cloud_app/screens/root_shell.dart';
import '../services/api_service.dart';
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

class _ConnectionScreenState extends State<ConnectionScreen> {
  String? _error;
  String? _connectionMode;
  bool _connecting = false;

  @override
  void initState() {
    super.initState();

    _connectAutomatically();
  }

  Future<void> _connectAutomatically() async {
    AppLog.d('ConnectionScreen', '_connectAutomatically started');

    setState(() {
      _connecting = true;
      _error = null;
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
      setState(() {
        _connecting = false;
        _connectionMode = ApiService.connectionMode;
      });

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

    setState(() {
      _connecting = false;
      _connectionMode = ApiService.connectionMode;
    });

    // ------------------------------------------------------------
    // A1: THE OFFLINE LAPTOP IS NO LONGER A DEAD END.
    //
    // Signed in (or the online service is only unreachable): always
    // continue into the app. Home shows the offline badge when the
    // laptop cannot be reached; Account / Settings / Subscription
    // reach the Online Backend directly.
    //
    // D09: the old "not reachable" message was set and then
    // immediately navigated away from, so nobody ever saw it. It is
    // replaced by the pair prompt, which RootShell keeps visible
    // whenever this phone has no laptop session.
    // ------------------------------------------------------------

    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => RootShell(showPairPrompt: !paired),
      ),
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
                  'My Cloud',
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: AppSpacing.md),
                if (_connecting) ...[
                  // Fade in instead of flashing if the handshake is
                  // nearly instant.
                  const DelayedSpinner(),
                  const SizedBox(height: AppSpacing.lg),
                  Text(
                    'Connecting to your laptop...',
                    style: Theme.of(context).textTheme.bodyMedium,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    'Checking your local network and remote connection.',
                    style: Theme.of(context).textTheme.bodySmall,
                    textAlign: TextAlign.center,
                  ),
                ],
                if (!_connecting &&
                    _connectionMode != null &&
                    _connectionMode != 'offline') ...[
                  Text(
                    _connectionMode == 'local'
                        ? 'Connected locally'
                        : 'Connected remotely',
                    style: const TextStyle(
                      color: AppColors.accent,
                      fontSize: 13,
                    ),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: AppSpacing.lg),
                  Text(
                    _error!,
                    style: const TextStyle(
                      color: AppColors.danger,
                      fontSize: 13,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: AppSpacing.lg),
                  TextButton(
                    onPressed: _connectAutomatically,
                    child: const Text('Try Again'),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
