// lib/screens/pairing_screen.dart
//
// S9: check-code pairing. The user taps Start pairing; the laptop
// shows a 6-digit code; the user types it here. The phone works out
// the same code itself and sends the sign-in only if they match.
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:my_cloud_app/theme/app_colors.dart';
import '../services/api_service.dart';
import '../widgets/pressable_scale.dart';
import 'root_shell.dart';

class PairDeviceScreen extends StatefulWidget {
  const PairDeviceScreen({super.key, this.reason});

  /// Why this screen opened, shown above the code field. Null when
  /// the user opened pairing themselves.
  final String? reason;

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

  String? _error;

  @override
  void initState() {
    super.initState();

    // A session left from an earlier visit to this screen is dropped:
    // the user starts with a fresh code.
    ApiService.cancelSecurePairing();
  }

  // Steps 1-3: find the laptop and make it show a check code.
  Future<void> _startPairing() async {
    setState(() {
      _isBusy = true;
      _error = null;
    });

    final started = await ApiService.startSecurePairing();

    if (!mounted) return;

    setState(() {
      _isBusy = false;
      _codeShowing = started;
      _codeController.clear();

      if (!started) {
        _error = ApiService.lastPairError ??
            'Pairing could not start. Please try again.';
      }
    });
  }

  // Step 4: compare the typed code, then pair.
  Future<void> _pairLaptop() async {
    final code = _codeController.text.trim();

    if (code.length != 6) {
      setState(() {
        _error = 'Enter the 6-digit code shown on your laptop.';
      });
      return;
    }

    setState(() {
      _isBusy = true;
      _error = null;
    });

    var success = await ApiService.finishSecurePairing(code);

    if (!mounted) return;

    // D60: the laptop was removed from this account. Ask before
    // reactivating it; the same code is still valid for the retry.
    if (!success && ApiService.lastPairNeedsReactivation) {
      final confirmed = await _confirmReactivation();

      if (!mounted) return;

      if (!confirmed) {
        ApiService.cancelSecurePairing();

        setState(() {
          _isBusy = false;
          _codeShowing = false;
          _error = 'Pairing cancelled. This laptop is still removed '
              'from your account.';
        });
        return;
      }

      success = await ApiService.finishSecurePairing(code, reactivate: true);

      if (!mounted) return;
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

        if (ApiService.lastPairNeedsRestart) {
          _codeShowing = false;
          _codeController.clear();
        }

        // D54: show the real reason when there is one.
        _error = ApiService.lastPairError ??
            'Pairing failed. Check the code and try again.';
      });
    }
  }

  // D60: true only if the user chose Reactivate.
  Future<bool> _confirmReactivation() async {
    final answer = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Reactivate this laptop?'),
        content: const Text(
          'This laptop was removed from your account. Reactivate it '
          'and pair it with this phone?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Reactivate'),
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
                _codeShowing
                    ? 'A 6-digit check code is now showing on your laptop. '
                        'Type it here.'
                    : 'Make sure j-Cloud Server is running on your laptop '
                        'and this phone is on the same Wi-Fi, then tap '
                        'Start pairing.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 32),
              if (_codeShowing)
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
              // Press compress on the primary pairing action.
              PressableScale(
                child: SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: ElevatedButton(
                    onPressed: _isBusy
                        ? null
                        : (_codeShowing ? _pairLaptop : _startPairing),
                    child: _isBusy
                        ? const CircularProgressIndicator()
                        : Text(
                            _codeShowing ? 'PAIR LAPTOP' : 'START PAIRING',
                            style: TextStyle(color: AppColors.textPrimary),
                          ),
                  ),
                ),
              ),
              if (_codeShowing) ...[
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
