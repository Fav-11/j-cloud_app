import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

/// The first Flutter frame shown while the app's existing startup
/// services initialize.
///
/// This screen deliberately performs no authentication or navigation
/// decisions. The startup coordinator hands control to the existing
/// connection flow once initialization completes.
class SplashScreen extends StatefulWidget {
  const SplashScreen({
    super.key,
    required this.initialization,
  });

  final Future<void> Function() initialization;

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _fade;
  late final Animation<double> _scale;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 650),
    );
    _fade = CurvedAnimation(
      parent: _controller,
      curve: const Interval(0, 0.75, curve: Curves.easeOut),
    );
    _scale = Tween<double>(begin: 0.90, end: 1).animate(
      CurvedAnimation(
        parent: _controller,
        curve: Curves.easeOutCubic,
      ),
    );
    _controller.forward();
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    try {
      await widget.initialization();
    } catch (error) {
      if (mounted) {
        setState(() => _error = error);
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                FadeTransition(
                  opacity: _fade,
                  child: ScaleTransition(
                    scale: _scale,
                    child: const _JCloudMark(),
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 32),
                  _StartupError(
                    onRetry: () {
                      setState(() => _error = null);
                      unawaited(_initialize());
                    },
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

class _JCloudMark extends StatelessWidget {
  const _JCloudMark();

  @override
  Widget build(BuildContext context) {
    return Image.asset(
      'assets/brand/jc_logo.png',
      width: 164,
      height: 164,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.high,
    );
  }
}

class _StartupError extends StatelessWidget {
  const _StartupError({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        const Icon(
          Icons.error_outline_rounded,
          color: AppColors.danger,
          size: 24,
        ),
        const SizedBox(height: 10),
        Text(
          'J-Cloud could not finish starting up.',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: AppColors.textPrimary,
              ),
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          onPressed: onRetry,
          icon: const Icon(Icons.refresh_rounded, size: 18),
          label: const Text('Try Again'),
          style: OutlinedButton.styleFrom(
            foregroundColor: AppColors.accent,
            side: const BorderSide(color: AppColors.accent),
          ),
        ),
      ],
    );
  }
}
