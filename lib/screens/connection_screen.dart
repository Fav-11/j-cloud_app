// lib/screens/connection_screen.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:my_cloud_app/screens/root_shell.dart';
import '../services/api_service.dart';
import 'pairing_screen.dart';
import '../theme/app_colors.dart';
import '../theme/app_motion.dart';
import '../theme/app_tokens.dart';
import '../widgets/pressable_scale.dart';
import 'login_screen.dart';
import '../utils/app_log.dart';

/// The panel width above which the status page stops growing. The same
/// cap the auth screens use, so the whole splash -> connection -> login
/// flow reads as one surface.
const double _connectionPanelMaxWidth = 430;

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

    // Pairing is a precondition for every laptop connection: the resolver
    // refuses remote transports without it, so a phone that holds no laptop
    // session is offline by design, not because the laptop is unreachable.
    // "Pair your laptop" is the honest state here, and its copy makes no
    // reachability claim; reporting "connection failed" would be wrong.
    if (!ApiService.hasLaptopToken) {
      setState(() {
        _state = _ConnectionState.pairingInvalidated;
      });
      return;
    }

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

  /// Continues into the app when the laptop cannot be reached.
  ///
  /// The account lives on the Online Backend, so Settings, subscription
  /// details and the public Windows installer link stay usable while
  /// the laptop is off. RootShell shows a persistent offline indicator
  /// and every laptop-backed screen keeps its honest offline state.
  void _continueOffline() {
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => const RootShell(),
      ),
    );
  }

  /// The presentation of one state: everything the status page needs to
  /// draw, and nothing it needs to decide.
  ///
  /// The mapping below is FROZEN. It is not cosmetic copy that can be
  /// reworded freely: each row states what the decision chain above has
  /// already concluded, and the audit holds the app to that wording.
  ///
  /// - [verificationFailed] means "the laptop answered, but this pairing
  ///   could not be confirmed right now". It must never offer
  ///   "Pair now"/"Continue Offline" (that would claim the pairing is
  ///   gone) and its device status must read "Unverified", never
  ///   "Offline" or "Not paired".
  /// - [pairingInvalidated] means the laptop said this phone is not
  ///   paired. Its body therefore stops at "not paired with a laptop
  ///   yet" and does not repeat the headline.
  /// - [connectionFailed] means the laptop could not be reached at all,
  ///   so it is the only state that offers "Continue Offline" and the
  ///   only one that shows the footnote. Since 2026-12-09 it carries no
  ///   body sentence and no device card: the headline states the fact
  ///   ("Your laptop server is offline") and the owner asked for the
  ///   extra explanation box to be dropped.
  ///
  /// Changing a row here changes what the user is told about their
  /// security state, so change `test/connection_screen_state_test.dart`
  /// deliberately at the same time.
  _ConnectionView _viewFor(_ConnectionState state) {
    switch (state) {
      case _ConnectionState.checking:
        return const _ConnectionView(
          headline: 'Connecting to your laptop...',
          // No body sentence for the checking state either (2026-12-09):
          // the owner asked for the "checking your account and looking for
          // your laptop" line to go.
          body: '',
          busy: true,
        );

      case _ConnectionState.connected:
        return const _ConnectionView(
          headline: 'Connected',
          body: 'Your laptop is ready.',
        );

      case _ConnectionState.connectionFailed:
        return _ConnectionView(
          headline: 'Your laptop server is offline',
          // No body sentence: the headline already states the fact, and the
          // owner asked for the "offline or not on this network"
          // explanation to go (2026-12-09).
          body: '',
          showFootnote: true,
          actions: [
            // Primary action: retry the connection flow.
            _ConnectionAction(
              label: 'Try Again',
              icon: LucideIcons.rotateCw,
              style: _ConnectionActionStyle.primary,
              onPressed: _retryConnection,
            ),
            // Enter the app without the laptop. Account, billing and the
            // public installer link remain reachable; laptop files do not.
            _ConnectionAction(
              label: 'Continue Offline',
              icon: LucideIcons.wifiOff,
              style: _ConnectionActionStyle.secondary,
              onPressed: _continueOffline,
            ),
            // Secondary action: pair anyway — the pairing screen performs
            // its own discovery, so it can find a laptop on a different
            // network. Centred like "Continue Offline": the trailing
            // chevron and the left-aligned label of the tertiary pill
            // were dropped at the owner's direction.
            _ConnectionAction(
              label: 'Pair anyway',
              icon: LucideIcons.link,
              style: _ConnectionActionStyle.secondary,
              onPressed: _openPairing,
            ),
          ],
        );

      case _ConnectionState.pairingInvalidated:
        return _ConnectionView(
          headline: 'Pair your laptop',
          body: 'This phone is not paired with a laptop yet.',
          deviceStatus: 'Not paired',
          actions: [
            // Primary action: open the pairing screen.
            _ConnectionAction(
              label: 'Pair now',
              icon: LucideIcons.link,
              style: _ConnectionActionStyle.primary,
              onPressed: _openPairing,
            ),
            // Secondary action: continue without pairing — account and
            // subscription screens stay reachable via RootShell's pair
            // prompt.
            _ConnectionAction(
              label: 'Continue without pairing',
              icon: LucideIcons.arrowRight,
              style: _ConnectionActionStyle.secondary,
              onPressed: _continueWithoutPairing,
            ),
          ],
        );

      case _ConnectionState.verificationFailed:
        return _ConnectionView(
          headline: 'Could not verify your laptop',
          body: 'pairing could not be completed try again or resume pairing '
              '',
          deviceStatus: 'Unverified',
          deviceStatusIsWarning: true,
          actions: [
            _ConnectionAction(
              label: 'Try Again',
              icon: LucideIcons.rotateCw,
              style: _ConnectionActionStyle.primary,
              onPressed: _retryConnection,
            ),
            _ConnectionAction(
              label: 'Pair again',
              icon: LucideIcons.link,
              style: _ConnectionActionStyle.tertiary,
              onPressed: _openPairing,
            ),
          ],
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final view = _viewFor(_state);

    return Scaffold(
      backgroundColor: AppColors.background,
      body: DecoratedBox(
        // The auth backdrop, unchanged: the deep-olive wash the splash and
        // login screens already use, so this screen belongs to the same
        // flow instead of looking like a separate app.
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              AppColors.authBackdropTop,
              AppColors.authBackdropBottom,
            ],
          ),
        ),
        child: DecoratedBox(
          // One static radial glow behind the mark. Static only: a
          // shadowed or blended layer under an animated opacity is
          // rejected by Impeller on the target device.
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: const Alignment(0, -0.55),
              radius: 1.1,
              colors: [
                AppColors.accentGlow(0.05),
                AppColors.accentGlow(0),
              ],
            ),
          ),
          child: SafeArea(
            // Package D app defect 3: the status page is taller than a
            // landscape viewport. The SingleChildScrollView keeps every
            // action reachable in any orientation, and the LayoutBuilder +
            // ConstrainedBox(minHeight) pair gives the Center a finite
            // height equal to the viewport, so the content is centred
            // whenever it fits. A bare Center inside a scroll view receives
            // unbounded height and silently top-aligns instead.
            //
            // Nothing in the column below may be an Expanded or a Spacer:
            // the column lives in unbounded height and would crash.
            child: LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: constraints.maxHeight),
                  child: Center(
                    child: ConstrainedBox(
                      key: const Key('connection-panel'),
                      constraints: const BoxConstraints(
                        maxWidth: _connectionPanelMaxWidth,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.xxl,
                          vertical: AppSpacing.xxl,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // The brand row (logo chip + "J-Cloud"
                            // wordmark) and its retry icon button are gone
                            // at the owner's direction; "Try Again" still
                            // re-runs the decision chain.
                            _ConnectionMark(busy: view.busy),
                            // Kicker removed (2026-12-09): the mark sits closer to
                            // the headline on the spacing scale.
                            const SizedBox(height: AppSpacing.md),
                            Text(
                              view.headline,
                              textAlign: TextAlign.center,
                              // Never maxLines: the longest headline wraps
                              // to two lines on a phone and must stay one
                              // Text so it reads as one sentence.
                              style: const TextStyle(
                                color: AppColors.textPrimary,
                                fontSize: 26,
                                fontWeight: FontWeight.w700,
                                height: 1.15,
                                letterSpacing: -0.5,
                              ),
                            ),
                            // The offline state carries no body
                            // sentence: its headline states the fact, so
                            // the spacing the body used to provide moves
                            // into the empty case.
                            if (view.body.isEmpty)
                              const SizedBox(height: AppSpacing.xl)
                            else
                              Padding(
                                padding: const EdgeInsets.only(
                                  top: AppSpacing.md,
                                  bottom: AppSpacing.xl,
                                ),
                                child: Center(
                                  child: ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 304,
                                    ),
                                    child: Text(
                                      view.body,
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(
                                        color: AppColors.textSecondary,
                                        fontSize: 14,
                                        height: 1.5,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            if (view.deviceStatus != null) ...[
                              _ConnectionCard(
                                status: view.deviceStatus!,
                                statusIsWarning: view.deviceStatusIsWarning,
                              ),
                              const SizedBox(height: AppSpacing.xl),
                            ],
                            if (view.actions.isNotEmpty)
                              Column(
                                spacing: 10,
                                children: [
                                  for (final action in view.actions)
                                    _ActionPill(action: action),
                                ],
                              ),
                            if (view.showFootnote) ...[
                              const SizedBox(height: 18),
                              const _ConnectionFootnote(),
                            ],
                          ],
                        ),
                      ),
                    ),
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

// ---------------------------------------------------------------------------
// Presentation-only pieces. Private to this file: nothing else draws the
// connection status page, and keeping them here stops a one-screen layout
// from leaking into the shared widget library.
// ---------------------------------------------------------------------------

enum _ConnectionActionStyle { primary, secondary, tertiary }

/// One tappable row under the status copy.
///
/// [onPressed] is always one of the existing handlers on the state class,
/// so an action can never do anything the screen could not already do.
class _ConnectionAction {
  const _ConnectionAction({
    required this.label,
    required this.icon,
    required this.style,
    required this.onPressed,
  });

  final String label;
  final IconData icon;
  final _ConnectionActionStyle style;
  final VoidCallback onPressed;
}

/// Everything one state draws. See [_ConnectionScreenState._viewFor].
class _ConnectionView {
  const _ConnectionView({
    required this.headline,
    required this.body,
    this.deviceStatus,
    this.deviceStatusIsWarning = false,
    this.showFootnote = false,
    this.actions = const <_ConnectionAction>[],
    this.busy = false,
  });

  final String headline;
  final String body;

  /// Frozen per state: "Offline", "Not paired" or "Unverified". Null means
  /// no device card (checking / connected).
  final String? deviceStatus;

  /// Warning amber for "Offline" / "Unverified"; accent for "Not paired".
  final bool deviceStatusIsWarning;

  final bool showFootnote;
  final List<_ConnectionAction> actions;

  /// True while the first automatic attempt is still running.
  final bool busy;
}

/// The mark: the app logo in a glowing accent circle.
///
/// The designer mock used a radial-gradient orb here; the owner replaced
/// orbs with the app logo across the splash / connection / login flow, so
/// this deliberately shows the logo instead.
///
/// While [busy] the logo breathes using the motion language's loading
/// loop ([AppMotion.breathePeriod]): a slow scale oscillation with no
/// layout change. Only the logo's transform animates. The ring border and
/// halo shadow above it stay static, because a shadowed layer under an
/// animated opacity or transform is rejected by Impeller (see AppGlow in
/// app_tokens.dart). The loop starts after [AppMotion.breatheDelay] and
/// stops and rewinds the moment [busy] becomes false, so `pumpAndSettle`
/// terminates again once the connection check resolves.
class _ConnectionMark extends StatefulWidget {
  const _ConnectionMark({required this.busy});

  /// True while the automatic connection check is still running.
  final bool busy;

  @override
  State<_ConnectionMark> createState() => _ConnectionMarkState();
}

class _ConnectionMarkState extends State<_ConnectionMark>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: AppMotion.breathePeriod,
  );

  late final Animation<double> _breath = Tween<double>(
    begin: 1.0,
    end: 1.0 + AppMotion.breatheAmplitude,
  ).animate(
    CurvedAnimation(
      parent: _controller,
      curve: AppMotion.breatheCurve,
    ),
  );

  Timer? _startDelay;

  bool _reducedMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();

    // MediaQuery does not exist in initState; this is the earliest safe
    // point to read the OS reduced-motion setting (same pattern as
    // EntranceItem).
    _reducedMotion = AppMotion.disabledIn(context);
    _syncLoop();
  }

  @override
  void didUpdateWidget(_ConnectionMark oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.busy != widget.busy) _syncLoop();
  }

  /// Runs the loop only while the check is in flight and motion is
  /// allowed; every other path stops and rewinds it.
  void _syncLoop() {
    if (widget.busy && !_reducedMotion) {
      _startLoop();
    } else {
      _stopLoop();
    }
  }

  void _startLoop() {
    if (_startDelay != null || _controller.isAnimating) return;

    _startDelay = Timer(AppMotion.breatheDelay, () {
      _startDelay = null;

      if (!mounted || !widget.busy || _reducedMotion) return;

      _controller.repeat(reverse: true);
    });
  }

  /// Load-bearing for tests: once the state resolves, no endless ticker
  /// may keep `pumpAndSettle()` waiting.
  void _stopLoop() {
    _startDelay?.cancel();
    _startDelay = null;
    _controller.stop();
    _controller.value = 0.0;
  }

  @override
  void dispose() {
    _startDelay?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // The RepaintBoundary gives the golden test a stable capture region
    // (the mark's 116 dp-tall box); it does not change layout.
    final mark = RepaintBoundary(
      key: const Key('connection-mark'),
      child: ExcludeSemantics(
        child: SizedBox(
          width: 116,
          height: 116,
          child: DecoratedBox(
            // Static shadow only - it must never sit under the animated
            // transform (Impeller rule; see AppGlow in app_tokens.dart).
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: AppColors.accentGlow(0.18)),
              boxShadow: [
                BoxShadow(
                  color: AppColors.accentGlow(0.09),
                  blurRadius: 32,
                  spreadRadius: 1,
                ),
              ],
            ),
            child: Center(
              child: AnimatedBuilder(
                animation: _breath,
                // Cached outside the builder: a tick repaints only the
                // transform, never the 64 dp image.
                child: Image.asset(
                  'assets/brand/jc_logo.png',
                  width: 64,
                  height: 64,
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.high,
                ),
                builder: (context, child) => Transform.scale(
                  key: const Key('connection-mark-logo'),
                  scale: _breath.value,
                  child: child,
                ),
              ),
            ),
          ),
        ),
      ),
    );

    if (!widget.busy) return mark;

    return Semantics(
      label: 'Checking your connection',
      liveRegion: true,
      child: mark,
    );
  }
}


/// The laptop this screen is about, and the frozen status word for the
/// current state.
///
/// Only the states whose device status the audit pins draw this card:
/// "Not paired" (`pairingInvalidated`) and "Unverified"
/// (`verificationFailed`). The offline state does not — its headline
/// already says the laptop server is offline, and the owner asked for the
/// explanation box to be dropped (2026-12-09).
class _ConnectionCard extends StatelessWidget {
  const _ConnectionCard({
    required this.status,
    required this.statusIsWarning,
  });

  /// The frozen word for the current state.
  final String status;

  /// Amber for "Unverified"; accent for "Not paired".
  final bool statusIsWarning;

  @override
  Widget build(BuildContext context) {
    final Color statusColor =
        statusIsWarning ? AppColors.warning : AppColors.accent;

    return Container(
      key: const Key('connection-device-card'),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.divider),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: AppColors.accentGlow(0.09),
              borderRadius: BorderRadius.circular(AppRadius.md),
              border: Border.all(color: AppColors.accentGlow(0.38)),
            ),
            child: const Icon(
              LucideIcons.laptop,
              size: 18,
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'YOUR DEVICE',
                  style: const TextStyle(
                    color: AppColors.textTertiary,
                    fontSize: 9,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.7,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  'J-Cloud for Windows',
                  style: const TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Text(
            status,
            style: TextStyle(
              color: statusColor,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

/// A full-width pill action. Primary = accent gradient + glow, secondary =
/// surface + border, tertiary = secondary with a trailing chevron.
class _ActionPill extends StatelessWidget {
  const _ActionPill({required this.action});

  final _ConnectionAction action;

  @override
  Widget build(BuildContext context) {
    final style = action.style;
    final isPrimary = style == _ConnectionActionStyle.primary;
    final isTertiary = style == _ConnectionActionStyle.tertiary;
    final foreground = isPrimary ? AppColors.onAccent : AppColors.textPrimary;

    final labelStyle = TextStyle(
      color: foreground,
      fontSize: 14,
      fontWeight: isPrimary ? FontWeight.w700 : FontWeight.w600,
    );

    // Every label lives in a Flexible and is never ellipsised, so
    // "Continue without pairing" wraps instead of being cut at 1.3x text
    // scale.
    final label = isTertiary
        ? Expanded(
            child: Text(
              action.label,
              textAlign: TextAlign.start,
              style: labelStyle,
            ),
          )
        : Flexible(
            child: Text(
              action.label,
              textAlign: TextAlign.center,
              style: labelStyle,
            ),
          );

    return PressableScale(
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppRadius.full),
          gradient: isPrimary
              ? const LinearGradient(
                  colors: [AppColors.accent, AppColors.accentLight],
                )
              : null,
          color: isPrimary ? null : AppColors.surface,
          border: isPrimary ? null : Border.all(color: AppColors.divider),
          boxShadow: isPrimary ? AppGlow.soft : null,
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: BorderRadius.circular(AppRadius.full),
            onTap: action.onPressed,
            child: ConstrainedBox(
              // Minimum, not fixed: the pill grows with the text instead of
              // clipping it.
              constraints: const BoxConstraints(minHeight: 52),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.lg,
                  vertical: AppSpacing.sm,
                ),
                child: Row(
                  mainAxisAlignment: isTertiary
                      ? MainAxisAlignment.start
                      : MainAxisAlignment.center,
                  children: [
                    Icon(action.icon, size: 17, color: foreground),
                    const SizedBox(width: AppSpacing.sm),
                    label,
                    if (isTertiary) ...[
                      const SizedBox(width: 6),
                      const Icon(
                        LucideIcons.chevronRight,
                        size: 16,
                        color: AppColors.textTertiary,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The reassurance line, shown only when the laptop is unreachable.
class _ConnectionFootnote extends StatelessWidget {
  const _ConnectionFootnote();

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.only(top: 1.5),
          child: Icon(
            LucideIcons.info,
            size: 14,
            color: AppColors.accent,
          ),
        ),
        const SizedBox(width: 9),
        Expanded(
          child: Text(
            'Your account and settings stay available while your laptop is '
            'away.',
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
              height: 1.4,
            ),
          ),
        ),
      ],
    );
  }
}
