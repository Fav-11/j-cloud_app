// root_shell.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../services/api_service.dart';
import '../services/transfer_manager.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../widgets/nav_bounce_icon.dart';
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

  /// Drives the tab pages. Swipes and bottom-bar taps both move this
  /// controller, so the two navigation paths always stay in sync.
  final PageController _pageController = PageController();

  /// True while a bottom-bar tap is animating the pages. onPageChanged
  /// is ignored during that window so a multi-page jump (Home -> Settings)
  /// never activates the tabs it passes over.
  bool _animatingToTab = false;

  /// Dismissed locally so the prompt can be closed without re-login.
  bool _pairPromptDismissed = false;

  /// True when the account reports an unfinished pairing for this
  /// phone. Read-only: it changes the prompt wording, never resumes.
  bool _recoveryPending = false;

  final GlobalKey<AllowedFolderBrowserState> _foldersKey =
      GlobalKey<AllowedFolderBrowserState>();

  // F4: only tabs a user has actually opened get built. The original
  // code constructed all four children up front (IndexedStack does this
  // the moment it mounts), so Home, Files, Transfers and Settings all
  // issued their network work during the first frame. Each visited tab
  // is kept alive afterwards, so switching tabs never rebuilds state.
  final Set<int> _visitedTabs = <int>{0};

  Widget _tab(int index) {
    switch (index) {
      case 1:
        return AllowedFolderBrowser(key: _foldersKey);
      case 2:
        return const TransfersScreen();
      case 3:
        return const SettingsTab();
      default:
        return const HomeTab();
    }
  }

  /// Side effects that belong to opening [index]. Both navigation paths
  /// (swipe and tap) end up here, so they behave identically.
  void _activateTab(int index) {
    final wasVisited = _visitedTabs.contains(index);

    if (index == 1) {
      // F4: the Files tab builds on first open, so its State does
      // not exist yet when this runs. Refresh after the frame that
      // created it; on later visits refresh directly.
      if (wasVisited) {
        _foldersKey.currentState?.refresh();
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _foldersKey.currentState?.refresh();
        });
      }
    }

    // F10 Phase 3: refresh cloud saves when Transfers is opened.
    if (index == 2) {
      unawaited(TransferManager.instance.restoreCloudSaves());
    }

    _visitedTabs.add(index);
  }

  /// Called when a swipe settles on a new page.
  void _onPageChanged(int index) {
    if (_animatingToTab) return;
    if (index == _currentIndex) return;

    setState(() => _currentIndex = index);
    _activateTab(index);
  }

  /// Bottom-bar tap. The bar and icons update immediately; the pages
  /// follow with the same lightweight animation a swipe uses.
  Future<void> _selectTab(int index) async {
    if (index == _currentIndex) {
      // Tapping the tab you are already on keeps the previous behaviour.
      _activateTab(index);
      return;
    }

    setState(() => _currentIndex = index);

    _animatingToTab = true;
    try {
      await _pageController.animateToPage(
        index,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    } finally {
      _animatingToTab = false;
    }

    if (!mounted) return;

    // A swipe can interrupt the tap animation. Trust where the pages
    // actually settled so the bar and the visible tab never disagree.
    final settled = _pageController.page?.round() ?? index;
    if (settled != _currentIndex) {
      setState(() => _currentIndex = settled);
      _activateTab(settled);
    } else {
      _activateTab(index);
    }
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    // F10 Phase 3: at app start, show cloud saves the laptop is still
    // working on or that finished while the app was closed.
    unawaited(TransferManager.instance.restoreCloudSaves());

    // Read-only recovery lookup. Nothing resumes from here.
    unawaited(_refreshRecoveryPrompt());
  }

  /// Read-only lookup by this phone's draft id. The account remains
  /// the authority; a failed lookup simply keeps the normal prompt.
  Future<void> _refreshRecoveryPrompt() async {
    final pending = await ApiService.checkPendingRecovery();

    if (!mounted || pending == _recoveryPending) return;

    setState(() => _recoveryPending = pending);
  }

  /// True while a "Try again" check of the online service is running.
  bool _retryingOnline = false;

  Future<void> _retryOnline() async {
    if (_retryingOnline) return;

    setState(() => _retryingOnline = true);

    // Refreshes the plan too; the banner hides itself on success.
    // An explicit user retry must reach the network even though a
    // recent fetch may still sit inside fetchSubscriptionStatus's
    // reusable window (Phase 2 TTL), so refresh is forced.
    await ApiService.fetchSubscriptionStatus(forceRefresh: true);

    if (!mounted) return;

    setState(() => _retryingOnline = false);
  }

  /// Shown while the laptop is unreachable. This is deliberately
  /// separate from the online-service banner: the account is still
  /// available, but no laptop-backed file operation is.
  Widget _buildLaptopOfflineBanner() {
    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.md),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.danger, width: 1),
      ),
      child: Row(
        children: [
          const Icon(LucideIcons.wifiOff, color: AppColors.danger),
          const SizedBox(width: AppSpacing.sm),
          const Expanded(
            child: Text(
              'Offline — laptop unavailable. Files and file actions are '
              'unavailable until you reconnect.',
              style: TextStyle(
                color: AppColors.textPrimary,
                fontSize: 13,
                height: 1.3,
              ),
            ),
          ),
        ],
      ),
    );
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
        border: Border.all(color: AppColors.danger, width: 1),
      ),
      child: Row(
        children: [
          const Icon(LucideIcons.cloudOff, color: AppColors.danger),
          const SizedBox(width: AppSpacing.sm),
          const Expanded(
            child: Text(
              'j-Cloud online service is unreachable. '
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

  bool get _showPrompt => widget.showPairPrompt && !_pairPromptDismissed;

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
          Expanded(
            child: Text(
              _recoveryPending
                  ? 'Pairing didn’t finish. Tap Resume pairing to continue.'
                  : 'This phone is not paired with a laptop yet. '
                      'Pair it to access your files.',
              style: const TextStyle(
                color: AppColors.textPrimary,
                fontSize: 13,
                height: 1.3,
              ),
            ),
          ),
          TextButton(
            onPressed: () {
              Navigator.of(context)
                  .push(
                    MaterialPageRoute(
                      builder: (_) => const PairDeviceScreen(),
                    ),
                  )
                  .whenComplete(_refreshRecoveryPrompt);
            },
            child: Text(
              _recoveryPending ? 'Resume pairing' : 'Pair now',
              style: const TextStyle(color: AppColors.accent),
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
              // connectionRestored changes when the laptop resolution
              // crosses between offline and reachable, so the banner
              // appears and disappears with the real connection state.
              valueListenable: ApiService.connectionRestored,
              builder: (context, _, __) {
                final laptopOffline = ApiService.isOffline;

                return ValueListenableBuilder<bool>(
                  valueListenable: ApiService.onlineUnreachable,
                  builder: (context, onlineUnreachable, ___) {
                    final showOnline = onlineUnreachable && !laptopOffline;

                    if (!laptopOffline && !showOnline) {
                      return const SizedBox.shrink();
                    }

                    return Padding(
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.lg,
                        AppSpacing.lg,
                        AppSpacing.lg,
                        0,
                      ),
                      child: laptopOffline
                          ? _buildLaptopOfflineBanner()
                          : _buildOfflineBanner(),
                    );
                  },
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
              // PageView gives the horizontal swipe between tabs and the
              // slide transition in one, natively. Pages are still built
              // lazily: a tab only exists once it is swiped or tapped
              // into view, and _KeepAlivePage then preserves its state.
              child: PageView.builder(
                controller: _pageController,
                onPageChanged: _onPageChanged,
                itemCount: 4,
                itemBuilder: (context, index) {
                  return _KeepAlivePage(child: _tab(index));
                },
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
        onTap: _selectTab,
        // Task 2: each icon carries the small settle-on-select pop.
        // Colours are still applied by the bar's selected/unselected
        // item colours; nothing animates on first open.
        items: [
          BottomNavigationBarItem(
            icon: NavBounceIcon(
              icon: LucideIcons.layoutGrid,
              selected: _currentIndex == 0,
            ),
            label: 'Home',
          ),
          BottomNavigationBarItem(
            icon: NavBounceIcon(
              icon: LucideIcons.folder,
              selected: _currentIndex == 1,
            ),
            label: 'Files',
          ),
          BottomNavigationBarItem(
            icon: NavBounceIcon(
              icon: LucideIcons.arrowUpDown,
              selected: _currentIndex == 2,
            ),
            label: 'Transfers',
          ),
          BottomNavigationBarItem(
            icon: NavBounceIcon(
              icon: LucideIcons.settings,
              selected: _currentIndex == 3,
            ),
            label: 'Settings',
          ),
        ],
      ),
    );
  }
}

/// Keeps a root-shell tab alive once it has been opened, so swiping or
/// tapping away and back never rebuilds its state (the behaviour the
/// previous IndexedStack provided).
class _KeepAlivePage extends StatefulWidget {
  const _KeepAlivePage({required this.child});

  final Widget child;

  @override
  State<_KeepAlivePage> createState() => _KeepAlivePageState();
}

class _KeepAlivePageState extends State<_KeepAlivePage>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}
