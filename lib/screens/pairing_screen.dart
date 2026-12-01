// lib/screens/pairing_screen.dart
//
// S9: check-code pairing. The user taps Start pairing; the laptop
// shows a 6-digit code; the user types it here. The phone works out
// the same code itself and sends the sign-in only if they match.
//
// Recovery Step 5: an interrupted pairing leaves an account-authorised
// attempt. This screen offers an explicit Resume, a deliberate Cancel,
// and a confirmation before a new pairing replaces an unfinished one.
// Nothing resumes automatically.
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:my_cloud_app/theme/app_colors.dart';
import '../services/api_service.dart';
import '../widgets/pressable_scale.dart';
import 'root_shell.dart';

class PairDeviceScreen extends StatefulWidget {
  const PairDeviceScreen({
    super.key,
    this.reason,
    this.showCodeForTesting = false,
  });

  /// Why this screen opened, shown above the code field. Null when
  /// the user opened pairing themselves.
  final String? reason;

  /// TESTING SEAM: start with the check-code field showing so the
  /// pairing outcome UI can be exercised without a LAN discovery
  /// sweep. Production always leaves this false.
  @visibleForTesting
  final bool showCodeForTesting;

  // True once the user leaves this screen without pairing ("Not now"
  // or back). main.dart reads it so a laptop refusal does not reopen
  // this screen straight away and trap the user - for example a
  // Locked user who wants to buy a plan before pairing. Cleared by a
  // successful pairing; also resets when the app restarts.
  static bool dismissed = false;

  @override
  State<PairDeviceScreen> createState() => _PairDeviceScreenState();
}

class _PairDeviceScreenState extends State<PairDeviceScreen> {
  final _codeController = TextEditingController();

  bool _isBusy = false;
  bool _paired = false;

  // True while a check code is showing on the laptop.
  bool _codeShowing = false;

  bool _recoveryPending = false;

  // True only after the read-only check learned the unfinished pairing
  // this phone held is gone for good (the account answered that no
  // attempt is pending). The stale draft was discarded at the same
  // moment, so "RESUME PAIRING" must not be offered for it.
  bool _recoveryEnded = false;

  // True only for an honest "another pairing is running" result.
  bool _pairInProgress = false;

  String? _error;

  @override
  void initState() {
    super.initState();

    // A session left from an earlier visit to this screen is dropped:
    // the user starts with a fresh code.
    ApiService.cancelSecurePairing();

    if (widget.showCodeForTesting) {
      _codeShowing = true;
    }

    // Read-only. This never resumes anything by itself.
    _refreshRecoveryState();
  }

  Future<void> _refreshRecoveryState() async {
    final pending = await ApiService.checkPendingRecovery();

    if (!mounted) return;

    setState(() {
      _recoveryPending = pending;
      _recoveryEnded = !pending && ApiService.lastPairRecoveryExpired;
    });
  }

  // Steps 1-3: find the laptop and make it show a check code.
  Future<void> _startPairing({String? replaceAttemptId}) async {
    setState(() {
      _isBusy = true;
      _pairInProgress = false;
      _error = null;
    });

    final started = await ApiService.startSecurePairing(
      replaceAttemptId: replaceAttemptId,
    );

    if (!mounted) return;

    if (!started && ApiService.lastPairNeedsRecoveryReplace) {
      final attemptId = ApiService.lastPairRecoveryAttemptId;

      setState(() {
        _isBusy = false;
      });

      final confirmed = await _confirmReplaceRecovery();

      if (!mounted || !confirmed) {
        setState(() {
          _error = attemptId == null
              ? (ApiService.lastPairError ??
                  'A pairing did not finish. Tap Resume pairing to continue.')
              : 'A pairing did not finish. Resume it, or cancel it before '
                  'starting a new one.';
          _recoveryPending = true;
        });
        return;
      }

      await _startPairing(replaceAttemptId: attemptId);
      return;
    }

    setState(() {
      _isBusy = false;
      _codeShowing = started;
      _codeController.clear();

      if (!started) {
        if (ApiService.lastPairInProgress) {
          _pairInProgress = true;
          _error = null;
        } else {
          _error = ApiService.lastPairError ??
              'Pairing could not start. Please try again.';
        }
      }
    });
  }

  // Step 4: compare the typed code, then pair.
  Future<void> _pairLaptop({String? replaceAttemptId}) async {
    final code = _codeController.text.trim();

    if (code.length != 6) {
      setState(() {
        _error = 'Enter the 6-digit code shown on your laptop.';
      });
      return;
    }

    setState(() {
      _isBusy = true;
      _pairInProgress = false;
      _error = null;
    });

    var success = await ApiService.finishSecurePairing(
      code,
      replaceAttemptId: replaceAttemptId,
    );

    if (!mounted) return;

    // A pending unfinished pairing must not look like a removed laptop.
    if (!success && ApiService.lastPairNeedsRecoveryReplace) {
      setState(() {
        _isBusy = false;
        _codeShowing = false;
      });

      final confirmed = await _confirmReplaceRecovery();

      if (!mounted) return;

      if (confirmed) {
        final attemptId = ApiService.lastPairRecoveryAttemptId;
        final restarted = await ApiService.startSecurePairing(
          replaceAttemptId: attemptId,
        );

        if (!mounted) return;

        setState(() {
          _isBusy = false;
          _codeShowing = restarted;
          _recoveryPending = false;
          _error = restarted
              ? null
              : (ApiService.lastPairError ??
                  'Pairing could not restart. Please try again.');
        });
      } else {
        setState(() {
          _recoveryPending = true;
          _error = ApiService.lastPairError;
        });
      }

      return;
    }

    if (success) {
      _paired = true;
      PairDeviceScreen.dismissed = false;

      // D56: replace the whole stack, so a RootShell that opened
      // this screen via "Pair now" is not left underneath.
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(
          builder: (_) => const RootShell(),
        ),
        (route) => false,
      );
    } else {
      setState(() {
        _isBusy = false;

        if (ApiService.lastPairInProgress) {
          // An honest busy state: no Reactivate, no removed-laptop
          // claim, no second request, and the stale code is dropped.
          _pairInProgress = true;
          _codeShowing = false;
          _codeController.clear();
          _error = null;
        } else {
          if (ApiService.lastPairNeedsRestart) {
            _codeShowing = false;
            _codeController.clear();
          }

          // D54: show the real reason when there is one.
          _error = ApiService.lastPairError ??
              'Pairing failed. Check the code and try again.';
        }

        _recoveryPending =
            ApiService.lastPairNeedsRecoveryReplace || _recoveryPending;
      });
    }
  }

  Future<void> _resumePairing() async {
    setState(() {
      _isBusy = true;
      _error = null;
    });

    final resumed = await ApiService.resumeSecurePairing();

    if (!mounted) return;

    if (resumed) {
      _paired = true;
      PairDeviceScreen.dismissed = false;

      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(
          builder: (_) => const RootShell(),
        ),
        (route) => false,
      );
      return;
    }

    setState(() {
      _isBusy = false;
      _error = ApiService.lastPairError ??
          'Resume could not finish. Try again when your laptop and phone '
              'are on the same Wi-Fi network.';
      _recoveryPending = true;
    });
  }

  Future<void> _cancelRecovery() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Cancel unfinished pairing?'),
        content: const Text(
          'The unfinished pairing will end. Anything that already '
          'completed is not undone, and your laptop may need to be paired '
          'again.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Keep it'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Cancel pairing'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    setState(() {
      _isBusy = true;
      _error = null;
    });

    final ended = await ApiService.cancelPendingRecovery();

    if (!mounted) return;

    setState(() {
      _isBusy = false;
      _recoveryPending = false;
      _error = ended
          ? 'The unfinished pairing was cancelled.'
          : (ApiService.lastPairError ??
              'The unfinished pairing could not be ended. It will expire '
                  'on its own.');
    });
  }

  Future<bool> _confirmReplaceRecovery() async {
    final answer = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Start a new pairing?'),
        content: const Text(
          'A pairing with your laptop did not finish. Starting again ends '
          'that unfinished pairing. It cannot continue where it stopped, '
          'and anything already completed is not undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Keep waiting'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Start new pairing'),
          ),
        ],
      ),
    );

    return answer == true;
  }

  // Throw away the code on the laptop and get a new one.
  void _startAgain() {
    ApiService.cancelSecurePairing();

    setState(() {
      _codeShowing = false;
      _error = null;
      _codeController.clear();
    });
  }

  // Leave without pairing. If this screen was opened on top of the
  // app, go back to it; if it is the only screen (opened by a laptop
  // refusal), open the app with the pair prompt still showing, so the
  // account and subscription screens stay reachable.
  void _notNow() {
    PairDeviceScreen.dismissed = true;

    final navigator = Navigator.of(context);

    if (navigator.canPop()) {
      navigator.pop();
    } else {
      navigator.pushReplacement(
        MaterialPageRoute(
          builder: (_) => const RootShell(showPairPrompt: true),
        ),
      );
    }
  }

  @override
  void dispose() {
    if (!_paired) {
      PairDeviceScreen.dismissed = true;
      ApiService.cancelSecurePairing();
    }
    _codeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final showBusy = _pairInProgress;
    final showRecovery = !showBusy && _recoveryPending && !_codeShowing;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Pair Your Laptop'),
      ),
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: SingleChildScrollView(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(
                LucideIcons.laptop,
                size: 80,
              ),
              const SizedBox(height: 24),
              const Text(
                'Connect your laptop',
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.bold,
                ),
              ),
              if (widget.reason != null) ...[
                const SizedBox(height: 12),
                Text(
                  widget.reason!,
                  style: const TextStyle(
                    color: Colors.orange,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
              const SizedBox(height: 12),
              Text(
                showBusy
                    ? 'Another pairing step is still running. Wait a moment, '
                        'then open this screen again.'
                    : showRecovery
                        ? 'Pairing didn’t finish. Tap Resume pairing to continue.'
                        : _codeShowing
                            ? 'A 6-digit check code is now showing on your '
                                'laptop. Type it here.'
                            : 'Make sure j-Cloud Server is running on your '
                                'laptop and this phone is on the same Wi-Fi, '
                                'then tap Start pairing.',
                textAlign: TextAlign.center,
              ),
              if (_recoveryEnded && !showBusy) ...[
                const SizedBox(height: 12),
                Text(
                  'The pairing you had halfway done is gone for good, so '
                  'there is nothing to resume. Start pairing again whenever '
                  'you are ready.',
                  style: const TextStyle(
                    color: Colors.orange,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
              const SizedBox(height: 32),
              if (_codeShowing && !showBusy)
                TextField(
                  controller: _codeController,
                  keyboardType: TextInputType.number,
                  maxLength: 6,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 28,
                    letterSpacing: 8,
                  ),
                  decoration: const InputDecoration(
                    hintText: '000000',
                    counterText: '',
                  ),
                ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: const TextStyle(
                    color: Colors.red,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
              const SizedBox(height: 24),
              // While another pairing runs there is only a safe exit: no
              // new attempt and no stale code action.
              if (!showBusy)
                PressableScale(
                child: SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: ElevatedButton(
                    onPressed: _isBusy
                        ? null
                        : showRecovery
                            ? _resumePairing
                            : (_codeShowing ? _pairLaptop : _startPairing),
                    child: _isBusy
                        ? const CircularProgressIndicator()
                        : Text(
                            showRecovery
                                ? 'RESUME PAIRING'
                                : (_codeShowing
                                    ? 'PAIR LAPTOP'
                                    : 'START PAIRING'),
                            style: TextStyle(color: AppColors.textPrimary),
                          ),
                  ),
                ),
              ),
              if (showRecovery) ...[
                const SizedBox(height: 12),
                TextButton(
                  onPressed: _isBusy ? null : _cancelRecovery,
                  child: const Text('Cancel pairing'),
                ),
                TextButton(
                  onPressed: _isBusy
                      ? null
                      : () => _startPairing(
                            replaceAttemptId:
                                ApiService.lastPairRecoveryAttemptId,
                          ),
                  child: const Text('Start a new pairing'),
                ),
              ],
              if (_codeShowing && !showBusy) ...[
                const SizedBox(height: 12),
                TextButton(
                  onPressed: _isBusy ? null : _startAgain,
                  child: const Text(
                    'Start again',
                  ),
                ),
              ],
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: AppColors.onAccent,
                    backgroundColor: AppColors.danger,
                  ),
                  onPressed: _isBusy ? null : _notNow,
                  child: const Text(
                    'Not now',
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
