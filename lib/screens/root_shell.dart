// root_shell.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../services/api_service.dart';
import '../services/transfer_manager.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import 'allowed_folder_browser.dart';
import 'home_tab.dart';
import 'pairing_screen.dart';
import 'settings_tab.dart';
import 'transfers_screen.dart';

class RootShell extends StatefulWidget {
  /// When true, a persistent prompt invites the user to pair their
  /// laptop. Set by the login screen when the phone is signed in but
  /// not yet paired (or the laptop was unreachable at login).
  ///
  /// Defaults to false, so every existing call site keeps the previous
  /// behaviour unchanged.
  final bool showPairPrompt;

  const RootShell({
    super.key,
    this.showPairPrompt = false,
  });

  @override
  State<RootShell> createState() => _RootShellState();
}

class _RootShellState extends State<RootShell> {
  int _currentIndex = 0;

  /// Dismissed locally so the prompt can be closed without re-login.
  bool _pairPromptDismissed = false;

  final GlobalKey<AllowedFolderBrowserState> _foldersKey =
      GlobalKey<AllowedFolderBrowserState>();
  late final List<Widget> _tabs;

  @override
  void initState() {
    super.initState();
    _tabs = [
      const HomeTab(),
      AllowedFolderBrowser(key: _foldersKey),
      const TransfersScreen(),
      const SettingsTab(),
    ];
    // F10 Phase 3: at app start, show cloud saves the laptop is still
    // working on or that finished while the app was closed.
    unawaited(TransferManager.instance.restoreCloudSaves());
  }

  /// True while a "Try again" check of the online service is running.
  bool _retryingOnline = false;

  Future<void> _retryOnline() async {
    if (_retryingOnline) return;

    setState(() => _retryingOnline = true);

    // Refreshes the plan too; the banner hides itself on success.
    await ApiService.fetchSubscriptionStatus();

    if (!mounted) return;

    setState(() => _retryingOnline = false);
  }

  /// D07a: shown while the online service cannot be reached. The app
  /// keeps working on the saved plan in the meantime.
  Widget _buildOfflineBanner() {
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
          const Icon(LucideIcons.cloudOff, color: AppColors.danger),
          const SizedBox(width: AppSpacing.sm),
          const Expanded(
            child: Text(
              'My Cloud online service is unreachable. '
              'Some features may be limited.',
              style: TextStyle(
                color: AppColors.textPrimary,
                fontSize: 13,
                height: 1.3,
              ),
            ),
          ),
          TextButton(
            onPressed: _retryingOnline ? null : _retryOnline,
            child: Text(
              _retryingOnline ? 'Checking...' : 'Try again',
              style: const TextStyle(color: AppColors.accent),
            ),
          ),
        ],
      ),
    );
  }

  bool get _showPrompt =>
      widget.showPairPrompt && !_pairPromptDismissed;

  Widget _buildPairPrompt() {
    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.md),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.accent, width: 2),
      ),
      child: Row(
        children: [
          const Icon(LucideIcons.laptop, color: AppColors.accent),
          const SizedBox(width: AppSpacing.sm),
          const Expanded(
            child: Text(
              'This phone is not paired with a laptop yet. '
              'Pair it to access your files.',
              style: TextStyle(
                color: AppColors.textPrimary,
                fontSize: 13,
                height: 1.3,
              ),
            ),
          ),
          TextButton(
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const PairDeviceScreen(),
                ),
              );
            },
            child: const Text(
              'Pair now',
              style: TextStyle(color: AppColors.accent),
            ),
          ),
          IconButton(
            tooltip: 'Dismiss',
            icon: const Icon(
              LucideIcons.x,
              color: AppColors.textSecondary,
              size: 18,
            ),
            onPressed: () => setState(() => _pairPromptDismissed = true),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final show = _showPrompt;

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            ValueListenableBuilder<bool>(
              valueListenable: ApiService.onlineUnreachable,
              builder: (context, unreachable, _) {
                if (!unreachable) return const SizedBox.shrink();

                return Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.lg,
                    AppSpacing.lg,
                    AppSpacing.lg,
                    0,
                  ),
                  child: _buildOfflineBanner(),
                );
              },
            ),
            if (show)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.lg,
                  AppSpacing.lg,
                  AppSpacing.lg,
                  0,
                ),
                child: _buildPairPrompt(),
              ),
            Expanded(
              child: IndexedStack(
                index: _currentIndex,
                children: _tabs,
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _currentIndex,
        backgroundColor: AppColors.surface,
        selectedItemColor: AppColors.accent,
        unselectedItemColor: AppColors.textTertiary,
        onTap: (index) {
          if (index == 1) {
            _foldersKey.currentState?.refresh();
          }
          // F10 Phase 3: refresh cloud saves when Transfers is opened.
          if (index == 2) {
            unawaited(TransferManager.instance.restoreCloudSaves());
          }
          setState(() => _currentIndex = index);
        },
        items: const [
          BottomNavigationBarItem(
            icon: Icon(LucideIcons.layoutGrid),
            label: 'Home',
          ),
          BottomNavigationBarItem(
            icon: Icon(LucideIcons.folder),
            label: 'Files',
          ),
          BottomNavigationBarItem(
            icon: Icon(LucideIcons.arrowUpDown),
            label: 'Transfers',
          ),
          BottomNavigationBarItem(
            icon: Icon(LucideIcons.settings),
            label: 'Settings',
          ),
        ],
      ),
    );
  }
}