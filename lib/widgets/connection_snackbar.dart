// lib/widgets/connection_snackbar.dart
//
// The state-machine half of the persistent floating snackbar design
// (FLOATING_SNACKBAR_DESIGN.md §4.2).
//
// Before this widget, RootShell stacked three banners (laptop offline,
// online service unreachable, unfinished pairing) as inline cards, each
// wrapped in its own ValueListenableBuilder. This widget is the single
// seam between ApiService's connection state and one FloatingSnackbar.
//
// Rules kept from the design:
//
//  1. ONE snackbar at a time, priority Laptop Offline -> Reconnecting ->
//     Online Unreachable -> Pair Prompt. Lower banners stay hidden while
//     a higher one is up and fall back into place the moment it clears.
//     Reconnecting (P0-2) only ever appears while the laptop is still
//     sending bytes, i.e. when the app refused to declare it offline.
//  2. MANUAL dismiss only. No auto-dismiss timer.
//  3. Dismiss hides the snackbar and changes nothing else: connection
//     state, pairing state and subscription state all belong to
//     ApiService, and this widget never writes to them.
//  4. Re-show: a connection banner re-appears when its cause returns,
//     i.e. on a fresh false -> true transition of the notifier that
//     drives it. The pair prompt never re-shows after a dismiss.
//
// Listening: both sources are ValueNotifiers (connectionRestored,
// onlineUnreachable), so the machine reacts to events rather than
// polling. A ValueNotifier only notifies on a *change*, so an
// already-offline laptop (ApiService.isOffline is true from the first
// frame, because _connectionMode is seeded 'offline') never produces a
// callback: initState therefore seeds both notifiers explicitly. The
// seeded callbacks are observations, not transitions, so they clear no
// dismissal latch.
//
// Performance: nothing in this file animates. It rebuilds on a
// notifier change and hands a static configuration to FloatingSnackbar,
// which owns the single animation controller.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../services/api_service.dart';
import '../theme/app_colors.dart';
import 'floating_snackbar.dart';

/// Which of the four banners is (or is not) showing.
enum _BannerKind {
  laptopOffline,
  reconnecting,
  onlineUnreachable,
  pairPrompt,
}

class ConnectionSnackbar extends StatefulWidget {
  const ConnectionSnackbar({
    super.key,
    required this.showPairPrompt,
    required this.onPairPressed,
    this.recoveryPending = false,
    this.onRetryPressed,
    this.onDismiss,
  });

  /// Whether the pairing prompt may be considered at all. RootShell keeps
  /// its own `_pairPromptDismissed`, which is what sign-out resets.
  final bool showPairPrompt;

  /// Opens the pairing screen, exactly as the old _buildPairPrompt did.
  final VoidCallback onPairPressed;

  /// True when this phone has an unfinished pairing; changes the prompt
  /// wording from "Pair now" to "Resume pairing".
  final bool recoveryPending;

  /// Retries the online-service check. Null means no action button.
  final VoidCallback? onRetryPressed;

  /// Called after the user dismisses any banner. RootShell records the
  /// pair-prompt dismissal; connection banners carry no state to record.
  final VoidCallback? onDismiss;

  @override
  State<ConnectionSnackbar> createState() => _ConnectionSnackbarState();
}

class _ConnectionSnackbarState extends State<ConnectionSnackbar> {
  /// Highest-priority banner currently visible, or null for none.
  _BannerKind? _visible;

  /// Last observed values, so a notifier firing with an unchanged value
  /// can be recognised as "not a transition". Both are seeded by the
  /// first listener callback, which is an observation, not a transition.
  bool? _lastConnectionRestored;
  bool? _lastOnlineUnreachable;
  bool? _lastReconnecting;

  /// Per-cause dismissal. Clearing one of these is what lets a
  /// connection banner come back after the connection breaks again.
  bool _dismissedLaptop = false;
  bool _dismissedOnline = false;
  bool _dismissedReconnecting = false;

  /// The pair prompt never re-shows once dismissed.
  bool _pairPromptDismissed = false;

  @override
  void initState() {
    super.initState();

    ApiService.connectionRestored.addListener(_onConnectionChanged);
    ApiService.onlineUnreachable.addListener(_onOnlineUnreachableChanged);
    ApiService.reconnecting.addListener(_onReconnectingChanged);

    // A ValueNotifier only notifies on a *change*, so an
    // already-offline laptop (ApiService.isOffline is true from the
    // first frame, because _connectionMode is seeded 'offline') never
    // produces a callback: both notifiers are seeded here explicitly.
    // setState is allowed in initState; the seeded callbacks are
    // observations, not transitions, so they clear no dismissal latch.
    _onConnectionChanged();
    _onOnlineUnreachableChanged();
    _onReconnectingChanged();
  }

  @override
  void dispose() {
    ApiService.connectionRestored.removeListener(_onConnectionChanged);
    ApiService.onlineUnreachable.removeListener(_onOnlineUnreachableChanged);
    ApiService.reconnecting.removeListener(_onReconnectingChanged);
    super.dispose();
  }

  /// P0-2: "reconnecting" is the state a probe timeout produces while the
  /// laptop is demonstrably still sending. It is a fresh transition each
  /// time, so a dismissal only lasts until the next slow probe.
  void _onReconnectingChanged() {
    final reconnecting = ApiService.reconnecting.value;
    final first = _lastReconnecting == null;

    if (!first && _lastReconnecting == false && reconnecting) {
      _dismissedReconnecting = false;
    }

    _lastReconnecting = reconnecting;
    _sync();
  }

  /// The laptop banner follows `ApiService.isOffline`, a plain getter
  /// with no notifier. The laptop's transitions are already reported
  /// through `connectionRestored` (false whenever a resolution ends
  /// offline), so re-reading `isOffline` here adds no new signal.
  void _onConnectionChanged() {
    final restored = ApiService.connectionRestored.value;
    final first = _lastConnectionRestored == null;

    // Rising edge of "offline": the cause came back, so a previous
    // dismissal no longer holds the banner down.
    if (!first && _lastConnectionRestored == true && !restored) {
      _dismissedLaptop = false;
    }

    _lastConnectionRestored = restored;
    _sync();
  }

  void _onOnlineUnreachableChanged() {
    final unreachable = ApiService.onlineUnreachable.value;
    final first = _lastOnlineUnreachable == null;

    if (!first && _lastOnlineUnreachable == false && unreachable) {
      _dismissedOnline = false;
    }

    _lastOnlineUnreachable = unreachable;
    _sync();
  }

  @override
  void didUpdateWidget(ConnectionSnackbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // showPairPrompt / recoveryPending come from RootShell's state.
    _sync();
  }

  /// The whole state machine: given the live causes and the dismissal
  /// latches, decide which single banner belongs on screen.
  _BannerKind? _desired() {
    if (ApiService.isOffline) {
      return _dismissedLaptop ? null : _BannerKind.laptopOffline;
    }

    // Only reachable while connected: the offline verdict clears the flag
    // (ApiService), so a real loss still shows "Laptop offline".
    if (ApiService.reconnecting.value) {
      return _dismissedReconnecting ? null : _BannerKind.reconnecting;
    }

    if (ApiService.onlineUnreachable.value) {
      return _dismissedOnline ? null : _BannerKind.onlineUnreachable;
    }

    if (widget.showPairPrompt && !_pairPromptDismissed) {
      return _BannerKind.pairPrompt;
    }

    return null;
  }

  void _sync() {
    final desired = _desired();
    if (desired == _visible) return;
    setState(() => _visible = desired);
  }

  void _dismiss() {
    final visible = _visible;
    if (visible == null) return;

    switch (visible) {
      case _BannerKind.laptopOffline:
        _dismissedLaptop = true;
        break;
      case _BannerKind.reconnecting:
        _dismissedReconnecting = true;
        break;
      case _BannerKind.onlineUnreachable:
        _dismissedOnline = true;
        break;
      case _BannerKind.pairPrompt:
        _pairPromptDismissed = true;
        break;
    }

    _visible = null;
    setState(() {});

    // RootShell records nothing here beyond notifying its parent
    // callers; the pairing screen keeps its own static dismissed flag.
    widget.onDismiss?.call();
  }

  @override
  Widget build(BuildContext context) {
    switch (_visible) {
      case null:
        return const SizedBox.shrink();
      case _BannerKind.laptopOffline:
        return FloatingSnackbar(
          key: const ValueKey('connection_snackbar_laptop'),
          title: 'Laptop offline',
          message: 'Your laptop is unreachable. '
              'Files and file actions are unavailable until you reconnect.',
          icon: LucideIcons.wifiOff,
          onDismiss: _dismiss,
          addStatusBarInset: false,
        );
      case _BannerKind.reconnecting:
        return FloatingSnackbar(
          key: const ValueKey('connection_snackbar_reconnecting'),
          title: 'Reconnecting…',
          message: 'Your laptop is busy sending or receiving the transfer. '
              'The connection is still live; this will settle on its own.',
          icon: LucideIcons.refreshCw,
          backgroundColor: const Color(0xFF3A2B00),
          borderColor: AppColors.warning,
          iconColor: AppColors.warning,
          onDismiss: _dismiss,
          addStatusBarInset: false,
        );
      case _BannerKind.onlineUnreachable:
        return FloatingSnackbar(
          key: const ValueKey('connection_snackbar_online'),
          title: 'Online service unreachable',
          message: 'j-Cloud online service is unreachable. '
              'Some features may be limited.',
          icon: LucideIcons.cloudOff,
          actionLabel: widget.onRetryPressed == null ? null : 'Try again',
          onAction: widget.onRetryPressed,
          onDismiss: _dismiss,
          addStatusBarInset: false,
        );
      case _BannerKind.pairPrompt:
        return FloatingSnackbar(
          key: const ValueKey('connection_snackbar_pair'),
          title: widget.recoveryPending
              ? 'Pairing didn’t finish'
              : 'Not paired with a laptop',
          message: widget.recoveryPending
              ? 'Tap Resume pairing to continue.'
              : 'This phone is not paired with a laptop yet. '
                  'Pair it to access your files.',
          icon: LucideIcons.laptop,
          iconColor: AppColors.accent,
          actionLabel: widget.recoveryPending ? 'Resume pairing' : 'Pair now',
          onAction: widget.onPairPressed,
          onDismiss: _dismiss,
          addStatusBarInset: false,
        );
    }
  }
}