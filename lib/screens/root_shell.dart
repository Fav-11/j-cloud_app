// root_shell.dart
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../services/api_service.dart';
import '../services/transfer_manager.dart';
import '../theme/app_colors.dart';
import '../theme/app_motion.dart';
import '../theme/app_tokens.dart';
import '../widgets/connection_snackbar.dart';
import '../widgets/nav_bounce_icon.dart';
import '../widgets/pressable_scale.dart';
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

  /// Mirrors the visible tab so Settings can re-check for an app update
  /// each time its tab is opened. Only [SettingsTab] listens today.
  final ValueNotifier<int> _activeTab = ValueNotifier<int>(0);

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
        return SettingsTab(activeTab: _activeTab);
      default:
        return const HomeTab();
    }
  }

  /// Side effects that belong to opening [index]. Both navigation paths
  /// (swipe and tap) end up here, so they behave identically.
  void _activateTab(int index) {
    if (_activeTab.value != index) _activeTab.value = index;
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
    _activeTab.dispose();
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

  bool get _showPrompt => widget.showPairPrompt && !_pairPromptDismissed;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // extendBody: the pages run to the bottom edge of the screen and
      // scroll under the floating capsule. Without it the scaffold
      // shrinks the body to sit above bottomNavigationBar, so the
      // capsule was stacked on a plain black band of scaffold
      // background that the tab content scrolled into and vanished
      // behind. Nothing about the capsule's own layout changed: it is
      // still shrink-wrapped, only the pages are taller now.
      extendBody: true,
      body: SafeArea(
        // `bottom: false` is what removes the black band. With the
        // default SafeArea the body was laid out to stop at the bottom
        // nav-bar inset, leaving a strip of bare Scaffold background
        // underneath the floating capsule; the tab pages scrolled into
        // that strip and simply disappeared. Letting the body run to the
        // screen's bottom edge means the pages scroll behind the
        // capsule itself, so content is visible the whole way down.
        bottom: false,
        // A Stack, not a Column: the snackbar floats over the tabs
        // instead of sitting in the layout above them. As a Column
        // child it reserved its full height on every rebuild even while
        // it was invisible (animation value 0), which pushed all four
        // tabs down and left a blank band above the Home logo. Nothing
        // in the tab pages is sized against the snackbar any more.
        child: Stack(
          children: [
            Positioned.fill(
              // The tab pages fill the whole body. The snackbar used to
              // sit here as a Column child above the pages, which is where
              // the blank band above the Home logo came from.
              child: Column(
                children: [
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
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              // The snackbar owns which connection banner is on screen, so
              // the shell no longer stacks three banners or decides
              // priority itself. When no banner is due it builds
              // SizedBox.shrink(), so the idle overlay takes no room out of
              // the pages and every tab starts directly under the SafeArea.
              child: ConnectionSnackbar(
                showPairPrompt: _showPrompt,
                recoveryPending: _recoveryPending,
                onPairPressed: () {
                  Navigator.of(context)
                      .push(
                        MaterialPageRoute(
                          builder: (_) => const PairDeviceScreen(),
                        ),
                      )
                      .whenComplete(_refreshRecoveryPrompt);
                },
                onRetryPressed: _retryOnline,
                onDismiss: () {
                  // Pair prompt dismiss only: the snackbar itself keeps the
                  // connection banners' per-cause dismissal state.
                  setState(() => _pairPromptDismissed = true);
                },
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: _FloatingNavCapsule(
        currentIndex: _currentIndex,
        onSelect: _selectTab,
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

/// The navigation destination shown on the capsule: an icon above a
/// visible text label, exactly as the redesigned bar renders it.
class _NavDestination {
  const _NavDestination(this.icon, this.label);

  final IconData icon;
  final String label;
}

/// Floating capsule navigation bar for [RootShell].
///
/// Replaces the previous Material [BottomNavigationBar]. The
/// destinations, their order and the tap plumbing are unchanged
/// (Home -> Files -> Transfers -> Settings, all routed through
/// `RootShell._selectTab`); only the presentation is new: a dark,
/// fully rounded capsule that floats above the page content.
/// Each destination is an equal-width cell with a line icon
/// above a visible label; the selected destination is wrapped in a
/// solid accent-filled stadium with onAccent glyphs.
///
/// It still occupies the Scaffold's `bottomNavigationBar` slot and is
/// wrapped in [SafeArea], so the scaffold shrinks the page area to
/// make room for it. Nothing overlays the pages and the layout stays
/// the Column it already was - no Stack, no `extendBody`.
class _FloatingNavCapsule extends StatelessWidget {
  const _FloatingNavCapsule({
    required this.currentIndex,
    required this.onSelect,
  });

  final int currentIndex;
  final ValueChanged<int> onSelect;

  /// Widest the capsule is allowed to grow on tablets/desktop, so it
  /// stays a floating pill instead of stretching edge-to-edge.
  static const double _maxCapsuleWidth = 560;

  static const List<_NavDestination> _destinations = <_NavDestination>[
    // A house for Home, not the reference's Cards square.
    _NavDestination(LucideIcons.house, 'Home'),
    // The app's own folder / up-down arrows / gear icons.
    _NavDestination(LucideIcons.folder, 'Files'),
    _NavDestination(LucideIcons.arrowUpDown, 'Transfers'),
    _NavDestination(LucideIcons.settings, 'Settings'),
  ];

  @override
  Widget build(BuildContext context) {
    final screenWidth = MediaQuery.sizeOf(context).width;
    // Phones narrower than ~360dp lose horizontal breathing room so the
    // labels and tap targets still fit; wider screens keep the standard
    // margin.
    final horizontalMargin = screenWidth < 360 ? AppSpacing.sm : AppSpacing.lg;
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          horizontalMargin,
          AppSpacing.sm,
          horizontalMargin,
          AppSpacing.md,
        ),
        // The capsule must shrink-wrap itself vertically. A Center would
        // size itself to the tallest constraint it is given - and in the
        // Scaffold's bottomNavigationBar slot that constraint is the whole
        // body height, because Scaffold reserves exactly the bar's own
        // measured height (scaffold.dart:1050) and subtracts it from the
        // page area (scaffold.dart:1061). Centering with a plain Center
        // therefore made the capsule as tall as the screen, and the
        // PageView above it was laid out with a height of 0. A
        // MainAxisSize.min Column keeps the bar exactly as tall as the
        // pill, so the pages keep the height they had.
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            LayoutBuilder(
              builder: (context, constraints) {
                final capsuleWidth =
                    math.min(constraints.maxWidth, _maxCapsuleWidth);
                return SizedBox(
                  width: capsuleWidth,
                  child: Container(
                    // 6 dp capsule padding all around.
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: AppColors.surface,
                      borderRadius: BorderRadius.circular(AppRadius.full),
                      border: Border.all(color: AppColors.divider),
                    ),
                    child: Row(
                      children: [
                        for (int i = 0; i < _destinations.length; i++)
                          Expanded(
                            child: _FloatingNavItem(
                              key: ValueKey(
                                  'root_nav_${_destinations[i].label}'),
                              icon: _destinations[i].icon,
                              label: _destinations[i].label,
                              selected: i == currentIndex,
                              onTap: () => onSelect(i),
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// One equal-width destination cell inside [_FloatingNavCapsule].
///
/// Icon above a visible label; the selected cell is wrapped in a
/// solid accent-filled stadium with onAccent glyphs, the unselected
/// ones are transparent with [AppColors.textSecondary] glyphs. The
/// selection is conveyed by fill, shape and font weight - not colour
/// alone. Focus draws a 2 dp accent ring (the pill always reserves
/// that ring, so focusing never shifts the layout).
class _FloatingNavItem extends StatefulWidget {
  const _FloatingNavItem({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  /// Minimum tap-target height for each destination.
  static const double _itemHeight = 56;

  /// Focus ring width. Reserved in the layout even when unfocused.
  static const double _ringWidth = 2;

  /// 19-22 dp icons.
  static const double _iconSize = 21;

  @override
  State<_FloatingNavItem> createState() => _FloatingNavItemState();
}

class _FloatingNavItemState extends State<_FloatingNavItem> {
  final FocusNode _focusNode = FocusNode();
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    // Stable identity for keyboard traversal and tests. This Flutter
    // version's FocusableActionDetector has no debugLabel parameter, so
    // the node is named directly.
    _focusNode.debugLabel = 'root_nav_${widget.label}';
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Selection colour/wash still settles in; only the glow halo is gone.
    final Duration settle =
        AppMotion.disabledIn(context) ? Duration.zero : AppMotion.normal;
    final selected = widget.selected;
    final foreground = selected ? AppColors.onAccent : AppColors.textSecondary;

    return Tooltip(
      // Hover / long-press affordance; the visible label makes this
      // redundant for sighted users but harmless to keep.
      message: widget.label,
      child: Semantics(
        label: widget.label,
        selected: selected,
        button: true,
        child: PressableScale(
          enabled: !AppMotion.disabledIn(context),
          // Fills the equal-width cell assigned by the surrounding Row;
          // tap area is the full cell (well over 48x48 dp), not just the
          // painted pill.
          child: FocusableActionDetector(
            focusNode: _focusNode,
            mouseCursor: SystemMouseCursors.click,
            // The ring tracks focus itself. onShowFocusHighlight is
            // suppressed while the interaction mode is "touch", which
            // would hide the ring from switch access, screen readers
            // and programmatic focus; the ring must show whenever the
            // item actually has focus.
            onFocusChange: (focused) {
              if (!mounted) return;
              setState(() => _focused = focused);
            },
            onShowHoverHighlight: (_) {},
            actions: <Type, Action<Intent>>{
              ActivateIntent: CallbackAction<ActivateIntent>(
                onInvoke: (_) {
                  widget.onTap();
                  return null;
                },
              ),
              ButtonActivateIntent: CallbackAction<ButtonActivateIntent>(
                onInvoke: (_) {
                  widget.onTap();
                  return null;
                },
              ),
            },
            child: GestureDetector(
              onTap: widget.onTap,
              // The unselected capsule is fully transparent, so
              // hit-test the whole cell rather than only painted parts.
              behavior: HitTestBehavior.opaque,
              child: AnimatedContainer(
                duration: settle,
                curve: AppMotion.arrive,
                height: _FloatingNavItem._itemHeight,
                padding: const EdgeInsets.all(_FloatingNavItem._ringWidth),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(AppRadius.full),
                  border: Border.all(
                    color: _focused ? AppColors.accent : Colors.transparent,
                    width: _FloatingNavItem._ringWidth,
                  ),
                ),
                child: AnimatedContainer(
                  duration: settle,
                  curve: AppMotion.arrive,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  decoration: BoxDecoration(
                    // Selected: the stadium pill. Unselected: nothing.
                    color: selected ? AppColors.accent : Colors.transparent,
                    borderRadius: BorderRadius.circular(AppRadius.full),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      IconTheme(
                        data: IconThemeData(size: _FloatingNavItem._iconSize, color: foreground),
                        // NavBounceIcon stays render-transparent: it takes
                        // its colour and size from the IconTheme above and
                        // adds the settle-on-select pop, which it holds
                        // back entirely under reduced motion.
                        child: NavBounceIcon(
                          icon: widget.icon,
                          selected: widget.selected,
                        ),
                      ),
                      const SizedBox(height: 2),
                      // The Semantics node above already announces the
                      // label; excluding the painted text keeps a single
                      // node instead of a merged "Home\nHome" label.
                      ExcludeSemantics(
                        child: Text(
                          widget.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            height: 1.25,
                            color: foreground,
                            fontWeight:
                                selected ? FontWeight.w700 : FontWeight.w500,
                            letterSpacing: 0.1,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
