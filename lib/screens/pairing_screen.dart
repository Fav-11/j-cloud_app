// lib/screens/pairing_screen.dart
import 'package:flutter/material.dart';

import '../services/api_service.dart';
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

  bool _isPairing = false;
  bool _paired = false;
  String? _error;

  Future<void> _pairLaptop() async {
    final code = _codeController.text.trim();

    if (code.length != 6) {
      setState(() {
        _error = 'Enter the 6-digit pairing code.';
      });
      return;
    }

    setState(() {
      _isPairing = true;
      _error = null;
    });

    // ------------------------------------------------------------
    // Find the laptop BEFORE pairing.
    //
    // pairLaptop() posts to ApiService._baseUrl, which defaults to
    // http://127.0.0.1:8000 - the phone itself. Only
    // resolveActiveUrl() replaces it with the laptop's real address
    // (saved address, LAN discovery, then remote tunnel). Without this
    // step the request is refused, because nothing is listening on the
    // phone's own loopback.
    // ------------------------------------------------------------

    final resolved = await ApiService.resolveActiveUrl();

    if (!mounted) return;

    if (!resolved) {
      setState(() {
        _isPairing = false;
        _error = 'Could not find your laptop. Make sure the My Cloud '
            'Server is running and this phone is on the same Wi-Fi '
            'network.';
      });
      return;
    }

    var success = await ApiService.pairLaptop(code);

    if (!mounted) return;

    // D60: the laptop was removed from this account. Ask before
    // reactivating it; the same code is still valid for the retry.
    if (!success && ApiService.lastPairNeedsReactivation) {
      final confirmed = await _confirmReactivation();

      if (!mounted) return;

      if (!confirmed) {
        setState(() {
          _isPairing = false;
          _error = 'Pairing cancelled. This laptop is still removed '
              'from your account.';
        });
        return;
      }

      success = await ApiService.pairLaptop(code, reactivate: true);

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
        _isPairing = false;
        // D54: show the laptop's real reason when it gave one.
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
                Icons.laptop_mac,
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
              const Text(
                'Enter the 6-digit pairing code shown on your My Cloud Server.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 32),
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
              SizedBox(
                width: double.infinity,
                height: 52,
                child: ElevatedButton(
                  onPressed: _isPairing ? null : _pairLaptop,
                  child: _isPairing
                      ? const CircularProgressIndicator()
                      : const Text('PAIR LAPTOP'),
                ),
              ),
              const SizedBox(height: 12),
              TextButton(
                onPressed: _isPairing ? null : _notNow,
                child: const Text('Not now'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
