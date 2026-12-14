// lib/services/connectivity_service.dart
//
// Connection re-resolution for My Cloud.
//
// WHY THIS EXISTS
// ---------------
// ApiService.resolveActiveUrl() is the only thing that finds the
// laptop, and until now it ran exactly once — from
// ConnectionScreen.initState(). Once the app was past that screen,
// nothing ever looked again. Three failures followed from that:
//
//   1. The laptop was down when the app opened. The user reached
//      RootShell in 'offline' mode and stayed there permanently,
//      even after starting the laptop, until they restarted the app.
//
//   2. The app was open when the laptop stopped. Nothing noticed,
//      and nothing recovered when it came back.
//
//   3. The laptop's LAN address changed (DHCP lease, different
//      network). The app kept using the stale address.
//
// This service closes all three by re-running the existing
// resolution logic at the moments where a change is likely:
//
//   * app resumed from background
//   * network interface changed (Wi-Fi to mobile data, etc.)
//   * a periodic timer, but ONLY while offline
//
// It deliberately contains no HTTP of its own. All transport,
// address discovery, subscription reading and token handling stay
// in ApiService — this only decides WHEN to ask it to look again.
//
// The retry timer is a recovery probe, not a heartbeat: it runs
// while the connection is down and stops the moment one succeeds,
// so a connected app performs no background polling on that path.

import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'api_service.dart';

/// A network interface and its addresses, used by
/// [ConnectivityService.hasLocalNetworkInterface] to decide whether the
/// phone has a usable local-network transport for LAN discovery.
///
/// Public so tests can construct instances deterministically without
/// needing real device interfaces (which [NetworkInterface] does not
/// let you construct directly because it is abstract).
class LocalNetworkInterface {
  final String name;
  final List<InternetAddress> addresses;

  const LocalNetworkInterface(this.name, this.addresses);
}

class ConnectivityService with WidgetsBindingObserver {
  ConnectivityService._();

  static final ConnectivityService instance = ConnectivityService._();

  // ------------------------------------------------------------
  // Tuning
  // ------------------------------------------------------------

  /// Delays between re-probes while disconnected: brisk at first,
  /// then backing off to once a minute, so a laptop that stays off
  /// does not cost a probe every 5 seconds forever. Resets to the
  /// first step on app resume, a network change, or a success.
  static const List<Duration> _retryIntervals = [
    Duration(seconds: 5),
    Duration(seconds: 10),
    Duration(seconds: 20),
    Duration(seconds: 40),
    Duration(seconds: 60),
  ];

  /// How often to re-check while CONNECTED.
  ///
  /// This exists for a different reason than the retry timer: it
  /// detects an address change (the laptop's LAN IP is not stable)
  /// while the app is otherwise working. It is a slow poll that
  /// usually does nothing.
  static const Duration _verifyInterval = Duration(seconds: 45);

  // ------------------------------------------------------------
  // State
  // ------------------------------------------------------------

  Timer? _retryTimer;

  /// Index into _retryIntervals for the next offline retry.
  int _retryAttempt = 0;
  Timer? _verifyTimer;
  StreamSubscription<List<ConnectivityResult>>? _networkSub;

  bool _started = false;

  /// Counter for periodic revocation checks while connected.
  /// Runs every ~5 minutes (verifyInterval * 7 = 45s * 7 = 315s ≈ 5 min).
  int _verifyCycleCount = 0;

  /// Item 3A: interface availability is not proof of laptop reachability.
  bool phoneNetworkAvailable = true;

  /// F5: true when the phone currently has a local-network transport.
  /// Resolution uses this to skip the LAN sweep on mobile data or
  /// airplane mode. When nothing has been observed yet it returns true,
  /// so behaviour is unchanged until the connectivity stream has run.
  bool get onWifi {
    // TESTING SEAM: lets a test describe the phone's transport without a
    // platform connectivity stream. Never set outside tests.
    final forced = onWifiOverrideForTesting;

    if (forced != null) return forced;

    final results = _lastNetwork;

    if (results == null) return true;

    return results.any(
      (r) => r == ConnectivityResult.wifi || r == ConnectivityResult.ethernet,
    );
  }

  /// TESTING SEAM: when non-null, [onWifi] reports this value instead of
  /// the observed interfaces. Production never assigns it.
  bool? onWifiOverrideForTesting;

  /// TESTING SEAM: overrides the interfaces that
  /// [hasLocalNetworkInterface()] inspects. Production leaves this null,
  /// so real device interfaces are used.
  Future<List<LocalNetworkInterface>> Function()? localInterfacesForTesting;

  /// True when the phone has an active local-network interface (Wi-Fi,
  /// hotspot, Ethernet, etc.) regardless of what connectivity_plus
  /// reports as the default internet transport. A phone hosting a
  /// hotspot has `ap0` even when its default transport is cellular, so
  /// this can be true while [onWifi] is false. Used to gate the LAN
  /// subnet sweep so a hotspot-hosting phone still discovers the laptop.
  Future<bool> hasLocalNetworkInterface() async {
    // Respect the testing seam so unit tests can force LAN gating
    // without real network interfaces.
    final forced = onWifiOverrideForTesting;

    if (forced != null) return forced;

    try {
      final List<LocalNetworkInterface> interfaces =
          localInterfacesForTesting != null
              ? await localInterfacesForTesting!()
              : await _realInterfaces();

      return interfaces.any((interface) {
        final name = interface.name.toLowerCase();

        final isLocalNetwork = name.startsWith('wlan') ||
            name.startsWith('ap') ||
            name.startsWith('swlan') ||
            name.startsWith('eth');

        if (!isLocalNetwork) return false;

        return interface.addresses.any(
          (a) => !a.isLoopback && a.type == InternetAddressType.IPv4,
        );
      });
    } catch (_) {
      return false;
    }
  }

  /// Reads the phone's real network interfaces and converts them to
  /// [LocalNetworkInterface] descriptors.
  Future<List<LocalNetworkInterface>> _realInterfaces() async {
    final raw = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );

    return raw
        .map(
          (i) => LocalNetworkInterface(i.name, i.addresses),
        )
        .toList();
  }

  /// Guards against overlapping resolutions. A resolve is a
  /// multi-step network operation (saved address, then LAN sweep,
  /// then remote) and can take seconds. Without this, a resume event
  /// and a timer tick can both start one.
  bool _resolving = false;

  /// Last observed network interfaces, so a stream event that does
  /// not actually change them is ignored. connectivity_plus can emit
  /// repeatedly with the same value.
  List<ConnectivityResult>? _lastNetwork;

  // ------------------------------------------------------------
  // Lifecycle
  // ------------------------------------------------------------

  /// Begin watching. Safe to call more than once.
  ///
  /// Call once, after ApiService.init(), from main().
  void start() {
    if (_started) return;
    _started = true;

    WidgetsBinding.instance.addObserver(this);

    _watchNetwork();

    // If the app is already offline at startup, begin probing
    // immediately rather than waiting for a resume that may never
    // come.
    if (ApiService.isOffline) {
      _startRetryTimer();
    } else {
      _startVerifyTimer();
    }

    if (kDebugMode) {
      debugPrint(
        'MY CLOUD: ConnectivityService started '
        '(mode=${ApiService.connectionMode})',
      );
    }
  }

  /// Stop watching and release everything.
  void stop() {
    if (!_started) return;
    _started = false;

    WidgetsBinding.instance.removeObserver(this);

    _retryTimer?.cancel();
    _retryTimer = null;

    _verifyTimer?.cancel();
    _verifyTimer = null;

    _networkSub?.cancel();
    _networkSub = null;
  }

  // ------------------------------------------------------------
  // App lifecycle — the main recovery path
  // ------------------------------------------------------------

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Resolve on resume. This is the single most valuable hook in
    // this file: it is exactly the moment a user returns to the app
    // after starting their laptop, or after walking back onto the
    // right Wi-Fi.
    if (state == AppLifecycleState.resumed) {
      _retryAttempt = 0;
      unawaited(recheck(reason: 'app resumed'));
      // Check for account deletion or device revocation on resume
      unawaited(_checkRevocationOnResume());
      return;
    }

    // While backgrounded there is no point burning battery on a
    // probe whose result nobody can see. Stop, and let the resume
    // hook restart it.
    if (state == AppLifecycleState.paused) {
      _retryTimer?.cancel();
      _retryTimer = null;
      _verifyTimer?.cancel();
      _verifyTimer = null;
    }
  }

  /// Check for account deletion or device revocation events.
  /// Only runs if the user is currently signed in (has online token).
  Future<void> _checkRevocationOnResume() async {
    if (ApiService.token == null || ApiService.token!.isEmpty) {
      return;
    }

    if (kDebugMode) {
      debugPrint('MY CLOUD: Checking revocation on resume...');
    }

    try {
      final revoked = await ApiService.checkRevocation();
      if (revoked && kDebugMode) {
        debugPrint('MY CLOUD: Revocation detected on resume, session cleared');
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('MY CLOUD: Revocation check error: $e');
      }
    }
  }

  // ------------------------------------------------------------
  // Network changes
  // ------------------------------------------------------------

  void _watchNetwork() {
    // Stream<List<ConnectivityResult>> is the current API shape.
    // A List is emitted because a device can hold several active
    // transports at once (Wi-Fi + VPN, for example).
    _networkSub = Connectivity().onConnectivityChanged.listen(
      (results) {
        if (_sameNetwork(results)) return;

        _lastNetwork = results;
        phoneNetworkAvailable = results.isNotEmpty &&
            results.any((r) => r != ConnectivityResult.none);
        // Cancel pending notification debounce promptly during handover.
        ApiService.notificationConnectionChecks.value++;

        // Losing every transport means resolution cannot succeed;
        // stop probing until something comes back, so we do not
        // emit a stream of guaranteed failures.
        if (results.isEmpty ||
            results.every((r) => r == ConnectivityResult.none)) {
          if (kDebugMode) {
            debugPrint('MY CLOUD: Network lost. Pausing probes.');
          }
          _retryTimer?.cancel();
          _retryTimer = null;
          return;
        }

        _retryAttempt = 0;
        unawaited(recheck(reason: 'network changed'));
      },
      onError: (Object error) {
        if (kDebugMode) {
          debugPrint('MY CLOUD: connectivity stream error → $error');
        }
      },
    );
  }

  bool _sameNetwork(List<ConnectivityResult> results) {
    final previous = _lastNetwork;

    if (previous == null) return false;
    if (previous.length != results.length) return false;

    for (var i = 0; i < results.length; i++) {
      if (previous[i] != results[i]) return false;
    }

    return true;
  }

  // ------------------------------------------------------------
  // Re-resolution
  // ------------------------------------------------------------

  /// Re-run address resolution and adjust the timers to match.
  ///
  /// Returns true when the laptop is reachable afterwards.
  ///
  /// The actual work is delegated wholesale to
  /// ApiService.resolveActiveUrl(). This method does not discover
  /// addresses, call the backend, or decide what "connected" means —
  /// it only decides when to ask, and what to do with the answer.
  Future<bool> recheck({required String reason}) async {
    // Already resolving: let that one finish rather than stacking a
    // second identical multi-second operation behind it.
    if (_resolving) return ApiService.isConnected;

    _resolving = true;

    if (kDebugMode) {
      debugPrint('MY CLOUD: Rechecking connection ($reason)...');
    }

    try {
      // A resolve that throws must not kill the timer chain. If it
      // did, the app would silently stop trying to recover — which
      // is the exact class of bug this file exists to remove.
      await ApiService.resolveActiveUrl();
    } catch (error) {
      if (kDebugMode) {
        debugPrint('MY CLOUD: Recheck threw → $error');
      }
    } finally {
      _resolving = false;
    }

    if (ApiService.isConnected) {
      _retryAttempt = 0;
      _startVerifyTimer();

      if (kDebugMode) {
        debugPrint(
          'MY CLOUD: ✅ Connected (mode=${ApiService.connectionMode})',
        );
      }

      return true;
    }

    final delay = _startRetryTimer();

    if (kDebugMode) {
      debugPrint(
        'MY CLOUD: Still offline. Will retry in '
        '${delay.inSeconds}s.',
      );
    }

    return false;
  }

  // ------------------------------------------------------------
  // Timers
  // ------------------------------------------------------------

  /// Schedules ONE offline retry and returns its delay. Each failed
  /// recheck() schedules the next, so the delay grows step by step.
  /// If the timer fires while another recheck is running, that
  /// recheck schedules the next retry when it finishes.
  Duration _startRetryTimer() {
    _verifyTimer?.cancel();
    _verifyTimer = null;

    _retryTimer?.cancel();

    final index = _retryAttempt < _retryIntervals.length
        ? _retryAttempt
        : _retryIntervals.length - 1;

    final delay = _retryIntervals[index];

    if (_retryAttempt < _retryIntervals.length) {
      _retryAttempt++;
    }

    _retryTimer = Timer(delay, () {
      _retryTimer = null;

      // stop() may have run between scheduling and firing.
      if (!_started) return;
      unawaited(recheck(reason: 'offline retry'));
    });

    return delay;
  }

  void _startVerifyTimer() {
    _retryTimer?.cancel();
    _retryTimer = null;

    _verifyTimer?.cancel();

    _verifyTimer = Timer.periodic(_verifyInterval, (_) {
      if (!_started) return;

      // F8: while connected the answer is almost always "nothing changed",
      // so first probe the current address with ONE health request.
      // A full resolve (saved address, LAN sweep, subscription) now runs
      // only when that probe says the laptop is gone - which is exactly
      // the laptop-moving case it exists to catch.
      unawaited(_verifyCheaply());
    });
  }

  Future<void> _verifyCheaply() async {
    if (_resolving) return;

    if (!ApiService.isConnected) {
      await recheck(reason: 'periodic verify');
      return;
    }

    _resolving = true;

    try {
      // When on Relay or Quick Tunnel, check whether the saved LAN
      // address has recovered before accepting the remote connection.
      // This is the LAN-recovery path: a transient hotspot hiccup that
      // caused a switch to remote is reversed as soon as LAN answers
      // again, without an expensive full LAN sweep.
      if (ApiService.connectionMode == 'remote') {
        final lanRecovered = await ApiService.probeSavedLanAddress();
        if (lanRecovered) {
          // LAN is back; nothing more to do this tick.
          _verifyCycleCount++;
          if (_verifyCycleCount >= 7) {  // 7 * 45s = 315s ≈ 5 minutes
            _verifyCycleCount = 0;
            unawaited(_checkRevocationPeriodic());
          }
          return;
        }
      }

      if (await ApiService.quickReachabilityProbe()) {
        // Nothing moved; skip the full resolve this tick.
        // Also run periodic revocation check every ~5 minutes.
        _verifyCycleCount++;
        if (_verifyCycleCount >= 7) {  // 7 * 45s = 315s ≈ 5 minutes
          _verifyCycleCount = 0;
          unawaited(_checkRevocationPeriodic());
        }
        return;
      }

      // P0-2: a probe timeout is not a verdict. If the laptop sent
      // anything within the evidence window - a chunk of the transfer in
      // progress, a health answer, an upload ack - it is alive, and the
      // probe simply lost a race it was allowed to lose. Escalating here
      // would run a LAN sweep and a full resolution against the very link
      // that is carrying the transfer, and end in "laptop offline" for a
      // laptop that never left. Re-check next tick instead.
      if (ApiService.shouldHoldOffOfflineVerdict) {
        ApiService.reconnecting.value = true;

        if (kDebugMode) {
          debugPrint(
            'MY CLOUD: Periodic probe timed out while laptop evidence is '
            'fresh; holding off the offline verdict.',
          );
        }

        return;
      }

      if (kDebugMode) {
        debugPrint('MY CLOUD: Periodic probe failed; escalating to resolve.');
      }
    } catch (error) {
      if (kDebugMode) {
        debugPrint('MY CLOUD: Periodic probe threw → $error');
      }
    } finally {
      _resolving = false;
    }

    await recheck(reason: 'periodic verify (probe failed)');
  }

  /// Periodic revocation check while connected.
  /// Runs approximately every 5 minutes.
  Future<void> _checkRevocationPeriodic() async {
    if (ApiService.token == null || ApiService.token!.isEmpty) {
      return;
    }

    if (kDebugMode) {
      debugPrint('MY CLOUD: Periodic revocation check...');
    }

    try {
      final revoked = await ApiService.checkRevocation();
      if (revoked && kDebugMode) {
        debugPrint('MY CLOUD: Revocation detected during periodic check, session cleared');
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('MY CLOUD: Periodic revocation check error: $e');
      }
    }
  }
}
