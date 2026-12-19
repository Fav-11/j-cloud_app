// lib/screens/home_tab.dart
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../models/api_result.dart';
import '../models/app_file.dart';
import '../services/api_service.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../widgets/app_snack_bar.dart';
import '../widgets/entrance_item.dart';
import '../widgets/file_list_item.dart';
import '../widgets/pressable_scale.dart';

import '../widgets/server_status_badge.dart';
import '../widgets/storage_card.dart';
import 'file_browser_screen.dart';
import 'file_details_sheet.dart';
import 'pairing_screen.dart';

class HomeTab extends StatefulWidget {
  const HomeTab({super.key});

  @override
  State<HomeTab> createState() => _HomeTabState();
}

class _HomeTabState extends State<HomeTab> with WidgetsBindingObserver {
  /// How often the system information card refreshes in the background.
  static const Duration _systemInfoRefreshInterval = Duration(seconds: 45);

  late Future<Map<String, double>?> _storageFuture;
  late Future<List<AppFile>> _recentFilesFuture;

  // S1: system info is held as VALUES, not a rotating Future. The old
  // code reassigned _sysInfoFuture every 10 seconds, which reset all
  // four FutureBuilders watching it back to ConnectionState.waiting -
  // the dashboard visibly disappeared into skeletons on every tick.
  // The last payload now stays on screen and each background refresh
  // swaps the notifier's value in place; only the widgets that show
  // CPU/RAM actually rebuild.
  final ValueNotifier<ApiResult<Map<String, dynamic>>?> _sysInfo =
      ValueNotifier<ApiResult<Map<String, dynamic>>?>(null);

  bool _sysInfoFetchInFlight = false;
  DateTime _lastSysInfoFetch = DateTime.fromMillisecondsSinceEpoch(0);

  Timer? _systemInfoTimer;
  Timer? _connectionTypeTimer;
  int? _connectionLatency;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _refreshData();
    _updateConnectionType();

    // F5: when resolution reconnects the laptop, refetch instead of
    // leaving the offline placeholders on screen until a manual action.
    ApiService.connectionRestored.addListener(_onConnectionRestored);

    // One source of truth: the card and the connection tiles both read
    // ApiService and rebuild on its transition notification, so a drop or
    // a transport switch shows up on both without the 15 s poll.
    ApiService.connectionStateChanges.addListener(_onConnectionStateChanged);

    // Periodic system info refresh when connected. The previous data
    // stays on screen during each refresh.
    _systemInfoTimer = Timer.periodic(_systemInfoRefreshInterval, (_) {
      if (mounted && !ApiService.isOffline) {
        _fetchSystemInfo();
      }
    });

    // Periodic latency update (every 15 seconds). The type badge is read
    // from ApiService during build, so it never waits for this tick.
    _connectionTypeTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted && ApiService.isConnected) {
        _updateConnectionType();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _systemInfoTimer?.cancel();
    _connectionTypeTimer?.cancel();
    ApiService.connectionRestored.removeListener(_onConnectionRestored);
    ApiService.connectionStateChanges
        .removeListener(_onConnectionStateChanged);
    _sysInfo.dispose();

    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Coming back to the foreground is when the on-screen CPU/RAM
    // figures are most stale, so refresh immediately.
    if (state == AppLifecycleState.resumed &&
        mounted &&
        !ApiService.isOffline) {
      _fetchSystemInfo(force: false);
    }
  }

  /// Fetches system info and publishes the result through the
  /// notifier. Never flips the UI back to a loading state: the last
  /// good payload stays visible while a refresh runs, and a failed
  /// background refresh keeps it too (only a failed FIRST load shows
  /// the error card).
  Future<void> _fetchSystemInfo({bool force = true}) async {
    if (!mounted || _sysInfoFetchInFlight) return;

    // Throttle overlapping callers (resume + timer + connection
    // restored can land in the same second).
    if (!force &&
        DateTime.now().difference(_lastSysInfoFetch) <
            _systemInfoRefreshInterval) {
      return;
    }

    _sysInfoFetchInFlight = true;
    _lastSysInfoFetch = DateTime.now();

    final result = await ApiService.fetchSystemInfoResult();

    _sysInfoFetchInFlight = false;

    if (!mounted) return;

    // Publish the result unless this is a background refresh that failed
    // and we already have a payload to keep on screen. The offline
    // short-circuit in _refreshData plants an unreachable placeholder;
    // any real probe result (even a failure) must replace it with the
    // actual answer (e.g. cloudOffline for a 503). Only the first failed
    // load shows the error card — after that, failed refreshes keep the
    // last payload visible.
    final hasPayload = result.isSuccess ||
        _sysInfo.value == null ||
        (_sysInfo.value!.failure?.kind == FailureKind.unreachable &&
            _sysInfo.value!.failure?.scope == ApiScope.laptop);

    if (hasPayload) {
      _sysInfo.value = result;
    }

    // F6: while the laptop answers, keep the saved wake details
    // current, so Wake laptop works once it is asleep.
    if (result.isSuccess) {
      ApiService.refreshSavedWakeInfo();
    }
  }

  Future<void> _updateConnectionType() async {
    int? latency;
    if (ApiService.isConnected) {
      latency = await ApiService.measureConnectionLatency();
    }
    if (mounted) {
      setState(() {
        _connectionLatency = latency;
      });
    }
  }

  void _onConnectionStateChanged() {
    if (!mounted) return;

    // The type badge and the tiles read ApiService during build, so a
    // rebuild is all they need. Latency stays on its own 15 s cadence: a
    // measurement here would re-enter the service on every transition
    // (including a failed probe that marks the link offline).
    setState(() {});
  }

  void _onConnectionRestored() {
    if (ApiService.connectionRestored.value && mounted) {
      _refreshData();
      _fetchSystemInfo();
    }
  }

  void _refreshData() {
    if (!mounted) return;

    // F5 offline short-circuit: no laptop request can succeed while
    // resolution says the phone is offline, so hand the UI its offline
    // content immediately instead of three visible fetch failures.
    // connectionRestored brings the real data back automatically.
    if (ApiService.isOffline) {
      setState(() {
        _storageFuture = Future<Map<String, double>?>.value();
        _recentFilesFuture = Future<List<AppFile>>.value(const <AppFile>[]);
      });

      // System info goes straight to its offline state without a
      // network round-trip.
      _sysInfo.value = ApiResult<Map<String, dynamic>>.error(
        FailureKind.unreachable,
        defaultMessageFor(FailureKind.unreachable, scope: ApiScope.laptop),
        scope: ApiScope.laptop,
      );

      return;
    }

    setState(() {
      _storageFuture = ApiService.fetchStorage();
      // D14 / F2: newest files across all allowed folders.
      _recentFilesFuture = ApiService.fetchRecentFiles();
    });

    // System info is published through the notifier, outside setState:
    // updating it rebuilds only the widgets that watch it.
    _fetchSystemInfo();
  }

  // ------------------------------------------------------------
  // F6: WAKE LAPTOP
  // ------------------------------------------------------------

  bool _waking = false;

  Future<void> _wakeLaptop() async {
    setState(() => _waking = true);

    final message = await ApiService.sendWakeSignal();

    if (!mounted) return;

    setState(() => _waking = false);

    AppSnackBar.show(ScaffoldMessenger.of(context), message);

    if (message.startsWith('Wake signal sent')) {
      Future<void>.delayed(const Duration(seconds: 30), () {
        if (mounted) _refreshData();
      });
    }
  }

  Widget _buildWakeButton() {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: TextButton.icon(
        style: TextButton.styleFrom(
          padding: EdgeInsets.zero,
          minimumSize: const Size(0, 32),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: _waking ? null : _wakeLaptop,
        icon: _waking
            ? const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: AppColors.accent,
                ),
              )
            : const Icon(
                LucideIcons.power,
                color: AppColors.accent,
                size: 16,
              ),
        label: const Text(
          'Wake laptop',
          style: TextStyle(color: AppColors.accent, fontSize: 13),
        ),
      ),
    );
  }

  String _getGreeting() {
    final hour = DateTime.now().hour;

    if (hour < 12) return 'GOOD MORNING';
    if (hour < 17) return 'GOOD AFTERNOON';

    return 'GOOD EVENING';
  }

  // ------------------------------------------------------------
  // CONNECTION STATUS
  // ------------------------------------------------------------

  /// What the system-info probe actually established.
  ///
  /// `info != null` conflated three different situations: the probe
  /// has not answered yet, the laptop could not be reached, and the
  /// laptop answered but refused. While the future was still pending
  /// this returned false, so the dashboard flashed OFFLINE on every
  /// open before settling. Now pending is its own state.
  ServerStatus _statusFor(ApiResult<Map<String, dynamic>>? result) {
    // No answer yet: the first probe is still running.
    if (result == null) return ServerStatus.checking;

    if (result.isSuccess) {
      // The laptop answered 200 but its online sign-in may be degraded
      // (internet down / token refresh inconclusive). That is cloudOffline,
      // not offline: the laptop is still serving on LAN, so the wake button
      // must not appear and the live connection type row stays.
      if (result.data?['online_signin'] == 'unavailable') {
        return ServerStatus.cloudOffline;
      }
      return ServerStatus.online;
    }

    final failure = result.failure!;

    switch (failure.kind) {
      case FailureKind.unauthorized:
      case FailureKind.forbidden:
      case FailureKind.planLimit:
        return ServerStatus.blocked;

      // 503 `online_unreachable`: the laptop is up and answered on LAN,
      // but it could not reach My Cloud to confirm this phone (internet
      // down, or the persisted verification record aged out past its
      // 7-day cap). Same shape as the `online_signin: unavailable`
      // 200 answer, so it shows BAD NETWORK CONNECTION: warning colour, live
      // connection-type row kept, and NO Wake button - the laptop is
      // not asleep, it is just unconfirmed. Only a genuinely
      // unreachable laptop gets the red OFFLINE pill and the wake
      // option.
      case FailureKind.unavailable:
        return ServerStatus.cloudOffline;

      default:
        return ServerStatus.unreachable;
    }
  }

  /// Small labelled status pill used in the header and the laptop card.
  Widget _buildConnectionPill({
    required bool compact,
    required ServerStatus status,
  }) {
    final Color color;
    final String longLabel;
    final String shortLabel;

    switch (status) {
      case ServerStatus.online:
        color = AppColors.success;
        longLabel = 'ONLINE';
        shortLabel = 'Connected';
        break;
      case ServerStatus.blocked:
        color = AppColors.warning;
        longLabel = 'ACTION NEEDED';
        shortLabel = 'Action needed';
        break;
      case ServerStatus.cloudOffline:
        color = AppColors.warning;
        longLabel = 'BAD NETWORK CONNECTION';
        shortLabel = 'Cloud offline';
        break;
      case ServerStatus.unreachable:
        color = AppColors.danger;
        longLabel = 'OFFLINE';
        shortLabel = 'Offline';
        break;
      case ServerStatus.checking:
        color = const Color.fromARGB(255, 255, 255, 255);
        longLabel = 'CHECKING\u2026';
        shortLabel = 'Checking\u2026';
        break;
    }

    if (compact) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              longLabel,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 9,
                fontWeight: FontWeight.w700,
                letterSpacing: .5,
              ),
            ),
          ],
        ),
      );
    }

    return Row(
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(
          shortLabel,
          style: const TextStyle(
            color: AppColors.textSecondary,
            fontSize: 12,
          ),
        ),
      ],
    );
  }

  /// Returns the appropriate icon for the connection type.
  IconData _getConnectionIcon(String connectionType) {
    switch (connectionType) {
      case 'LAN':
        return LucideIcons.wifi;
      case 'RELAY':
        return LucideIcons.server;
      case 'QUICK TUNNEL':
        return LucideIcons.cloud;
      case 'OFFLINE':
        return LucideIcons.monitorOff;
      default:
        return LucideIcons.helpCircle;
    }
  }

  /// Builds the connection type row with type, status, and latency.
  Widget _buildConnectionTypeRow() {
    final isConnected = ApiService.isConnected;
    final connectionType = ApiService.connectionType;

    // Determine status color
    Color statusColor;
    String statusText;

    if (!isConnected) {
      statusColor = AppColors.danger;
      statusText = 'Disconnected';
    } else {
      statusColor = AppColors.success;
      statusText = 'Connected';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Connection type and status row
        Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: statusColor.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: statusColor, width: 1),
              ),
              child: Text(
                connectionType,
                style: TextStyle(
                  color: statusColor,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.5,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: statusColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              statusText,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
        // Latency display
        if (isConnected && _connectionLatency != null) ...[
          const SizedBox(height: 4),
          Row(
            children: [
              Icon(
                LucideIcons.activity,
                color: AppColors.textTertiary,
                size: 12,
              ),
              const SizedBox(width: 4),
              Text(
                '${_connectionLatency}ms',
                style: const TextStyle(
                  color: AppColors.textTertiary,
                  fontSize: 11,
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: () async => _refreshData(),
          color: AppColors.accent,
          child: SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: EdgeInsets.fromLTRB(
              AppSpacing.xl,
              AppSpacing.md,
              AppSpacing.xl,
              AppSpacing.xxl + AppTokens.floatingCapsuleHeight,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // =========================================================
                // HEADER
                // =========================================================

                Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: AppColors.background,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Image.asset(
                        'assets/brand/jc_logo.png',
                        height: 70,
                      ),
                    ),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        'J-Cloud',
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    ValueListenableBuilder<ApiResult<Map<String, dynamic>>?>(
                      valueListenable: _sysInfo,
                      builder: (context, result, _) {
                        return _buildConnectionPill(
                          compact: true,
                          status: _statusFor(result),
                        );
                      },
                    ),
                  ],
                ),

                const SizedBox(height: 32),

                // =========================================================
                // GREETING
                // =========================================================

                ValueListenableBuilder<ApiResult<Map<String, dynamic>>?>(
                  valueListenable: _sysInfo,
                  builder: (context, result, _) {
                    final info = result?.data;

                    final username =
                        info?['username']?.toString().toUpperCase() ?? 'USER';

                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${_getGreeting()}, $username',
                          style: const TextStyle(
                            color: AppColors.textPrimary,
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            letterSpacing: 1.3,
                          ),
                        ),
                        const SizedBox(height: 5),
                      ],
                    );
                  },
                ),

                const SizedBox(height: 24),

                // =========================================================
                // CONNECTION CARD
                // =========================================================

                ValueListenableBuilder<ApiResult<Map<String, dynamic>>?>(
                  valueListenable: _sysInfo,
                  builder: (context, result, _) {
                    // "Connected Laptop" as a fallback name asserted a
                    // connection that may not exist. Stay neutral until
                    // the laptop actually names itself.
                    final laptopName =
                        result?.data?['laptop_name']?.toString() ??
                            'Your laptop';
                    return _DashboardCard(
                      child: Row(
                        children: [
                          Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color: AppColors.background,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Icon(
                              _getConnectionIcon(ApiService.connectionType),
                              color: AppColors.accent,
                              size: 23,
                            ),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  laptopName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: AppColors.textPrimary,
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 5),
                                _buildConnectionTypeRow(),
                                if (_statusFor(result) ==
                                    ServerStatus.unreachable)
                                  _buildWakeButton(),
                              ],
                            ),
                          ),
                          const Icon(
                            LucideIcons.chevronRight,
                            color: AppColors.textTertiary,
                          ),
                        ],
                      ),
                    );
                  },
                ),

                const SizedBox(height: 24),

                // =========================================================
                // CONNECTION METHODS
                // =========================================================

                const _SectionTitle(
                  title: 'Connect via',
                ),

                const SizedBox(height: 10),

                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _ConnectionMethodTile(
                      method: ConnectionMethod.lan,
                    ),
                    const SizedBox(height: 10),
                    _ConnectionMethodTile(
                      method: ConnectionMethod.relay,
                    ),
                    const SizedBox(height: 10),
                    _ConnectionMethodTile(
                      method: ConnectionMethod.quickTunnel,
                    ),
                  ],
                ),

                const SizedBox(height: 28),

                // =========================================================
                // STORAGE
                // =========================================================

                const _SectionTitle(
                  title: 'Storage',
                ),

                const SizedBox(height: 10),

                FutureBuilder<Map<String, double>?>(
                  future: _storageFuture,
                  builder: (context, snapshot) {
                    if (snapshot.connectionState == ConnectionState.waiting) {
                      return const ContainerSkeleton(
                        height: 150,
                      );
                    }

                    // Only show a figure when the laptop actually
                    // reported one; never invent a total.
                    final hasData = snapshot.data != null;

                    final used = snapshot.data?['usedGb'] ?? 0.0;

                    final total = snapshot.data?['totalGb'] ?? 0.0;

                    return StorageCard(
                      usedGb: used,
                      totalGb: total,
                      hasData: hasData,
                    );
                  },
                ),

                const SizedBox(height: 28),

                // =========================================================
                // SYSTEM INFORMATION
                // =========================================================

                const _SectionTitle(
                  title: 'System Information',
                ),

                const SizedBox(height: 10),

                ValueListenableBuilder<ApiResult<Map<String, dynamic>>?>(
                  valueListenable: _sysInfo,
                  builder: (context, result, _) {
                    // No payload yet: the first load is still running.
                    // Background refreshes never land here, because a
                    // failed refresh keeps the previous value.
                    if (result == null) {
                      return const ContainerSkeleton(
                        height: 300,
                      );
                    }

                    if (result.isFailure) {
                      return _SystemInfoErrorCard(
                        message: result.failure?.message,
                      );
                    }

                    final data = result.data!;
                    final cpu = data['cpu'] as Map<String, dynamic>? ?? {};
                    final ram = data['ram'] as Map<String, dynamic>? ?? {};
                    final windows =
                        data['windows'] as Map<String, dynamic>? ?? {};

                    return Column(
                      children: [
                        // CPU Card
                        _SystemInfoCard(
                          icon: LucideIcons.cpu,
                          title: 'CPU',
                          children: [
                            _SystemInfoRow(
                              label: 'Model',
                              value: cpu['model']?.toString() ?? 'Unknown',
                            ),
                            _SystemInfoRow(
                              label: 'Usage',
                              value:
                                  '${(cpu['usage_percent'] ?? 0).toStringAsFixed(1)}%',
                              trailing: LinearProgressIndicator(
                                value: ((cpu['usage_percent'] ?? 0) / 100)
                                    .clamp(0.0, 1.0),
                                backgroundColor: AppColors.background,
                                valueColor: AlwaysStoppedAnimation<Color>(
                                    AppColors.accent),
                                minHeight: 6,
                              ),
                            ),
                            _SystemInfoRow(
                              label: 'Cores',
                              value: cpu['cores_logical'] != null
                                  ? '${cpu['cores_physical'] ?? cpu['cores_logical']} cores / ${cpu['cores_logical']} threads'
                                  : 'Unknown',
                            ),
                          ],
                        ),

                        const SizedBox(height: 12),

                        // RAM Card
                        _SystemInfoCard(
                          icon: LucideIcons.hardDrive,
                          title: 'RAM',
                          children: [
                            _SystemInfoRow(
                              label: 'Total',
                              value: _formatBytes(ram['total_bytes'] ?? 0),
                            ),
                            _SystemInfoRow(
                              label: 'Used',
                              value: _formatBytes(ram['used_bytes'] ?? 0),
                            ),
                            _SystemInfoRow(
                              label: 'Available',
                              value: _formatBytes(ram['available_bytes'] ?? 0),
                            ),
                            _SystemInfoRow(
                              label: 'Usage',
                              value:
                                  '${(ram['usage_percent'] ?? 0).toStringAsFixed(1)}%',
                              trailing: LinearProgressIndicator(
                                value: ((ram['usage_percent'] ?? 0) / 100)
                                    .clamp(0.0, 1.0),
                                backgroundColor: AppColors.background,
                                valueColor: AlwaysStoppedAnimation<Color>(
                                    AppColors.accent),
                                minHeight: 6,
                              ),
                            ),
                          ],
                        ),

                        const SizedBox(height: 12),

                        // Windows Info Card
                        _SystemInfoCard(
                          icon: LucideIcons.monitor,
                          title: 'Windows',
                          children: [
                            _SystemInfoRow(
                              label: 'Version',
                              value:
                                  windows['version']?.toString() ?? 'Unknown',
                            ),
                            _SystemInfoRow(
                              label: 'Build',
                              value: windows['build']?.toString() ?? 'Unknown',
                            ),
                            _SystemInfoRow(
                              label: 'Edition',
                              value:
                                  windows['edition']?.toString() ?? 'Unknown',
                            ),
                            _SystemInfoRow(
                              label: 'Device Name',
                              value: windows['computer_name']?.toString() ??
                                  'Unknown',
                            ),
                          ],
                        ),
                      ],
                    );
                  },
                ),

                const SizedBox(height: 28),

                // =========================================================
                // QUICK ACCESS
                // =========================================================

                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const _SectionTitle(
                      title: 'Quick access',
                    ),
                    // PressableScale is a raw Listener, never a gesture
                    // competitor, so the GestureDetector inside keeps
                    // full tap ownership.
                    PressableScale(
                      child: GestureDetector(
                        onTap: () {
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => const FileBrowserScreen(
                                embedded: false,
                              ),
                            ),
                          );
                        },
                        child: const Row(
                          children: [
                            Text(
                              'View all',
                              style: TextStyle(
                                color: AppColors.accent,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Icon(
                              LucideIcons.chevronRight,
                              color: AppColors.accent,
                              size: 17,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),

                const SizedBox(height: 12),

                GridView.count(
                  crossAxisCount: 2,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  crossAxisSpacing: 12,
                  mainAxisSpacing: 12,
                  childAspectRatio: 1.55,
                  children: [
                    // Staggered entrance (AppMotion): the four cards
                    // arrive one after another on first open only; the
                    // transform/opacity cost is one small layer each.
                    EntranceItem(
                      index: 0,
                      child: PressableScale(
                        child: _QuickAccessCard(
                          icon: LucideIcons.fileText,
                          title: 'Documents',
                          onTap: () => _openCategory('Documents'),
                        ),
                      ),
                    ),
                    EntranceItem(
                      index: 1,
                      child: PressableScale(
                        child: _QuickAccessCard(
                          icon: LucideIcons.image,
                          title: 'Pictures',
                          onTap: () => _openCategory('Pictures'),
                        ),
                      ),
                    ),
                    EntranceItem(
                      index: 2,
                      child: PressableScale(
                        child: _QuickAccessCard(
                          icon: LucideIcons.video,
                          title: 'Videos',
                          onTap: () => _openCategory('Videos'),
                        ),
                      ),
                    ),
                    EntranceItem(
                      index: 3,
                      child: PressableScale(
                        child: _QuickAccessCard(
                          icon: LucideIcons.folder,
                          title: 'Other files',
                          onTap: () => _openCategory('Other files'),
                        ),
                      ),
                    ),
                  ],
                ),

                const SizedBox(height: 28),

                // =========================================================
                // RECENT FILES
                // =========================================================

                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const _SectionTitle(
                      title: 'Recent files',
                    ),
                    // PressableScale is a raw Listener, never a gesture
                    // competitor, so the GestureDetector inside keeps
                    // full tap ownership.
                    PressableScale(
                      child: GestureDetector(
                        onTap: () {
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => const FileBrowserScreen(
                                embedded: false,
                              ),
                            ),
                          );
                        },
                        child: const Row(
                          children: [
                            Text(
                              'View all',
                              style: TextStyle(
                                color: AppColors.accent,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Icon(
                              LucideIcons.chevronRight,
                              color: AppColors.accent,
                              size: 17,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),

                const SizedBox(height: 10),

                FutureBuilder<List<AppFile>>(
                  future: _recentFilesFuture,
                  builder: (context, snapshot) {
                    if (snapshot.connectionState == ConnectionState.waiting) {
                      return const Column(
                        children: [
                          ContainerSkeleton(height: 60),
                          SizedBox(height: 8),
                          ContainerSkeleton(height: 60),
                        ],
                      );
                    }

                    final items = snapshot.data ?? [];

                    if (items.isEmpty) {
                      return const Padding(
                        padding: EdgeInsets.symmetric(
                          vertical: 20,
                        ),
                        child: Center(
                          child: Text(
                            'No recent files',
                            style: TextStyle(
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ),
                      );
                    }

                    // -------------------------------------------------
                    // RECENTS, BY MODIFIED TIME
                    //
                    // D14 / F2: the laptop already returns the newest
                    // files across all allowed folders, newest first.
                    // The sort and cap below are kept as a harmless
                    // safety net (and cover the older-server fallback).
                    // -------------------------------------------------

                    final sorted = List<AppFile>.from(items)
                      ..sort(
                        (a, b) => b.modified.compareTo(a.modified),
                      );

                    final recentList = sorted.take(5).toList();

                    return ListView.separated(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: recentList.length,
                      separatorBuilder: (_, __) => const Divider(
                        height: 1,
                        color: AppColors.divider,
                      ),
                      itemBuilder: (context, i) {
                        final file = recentList[i];

                        // Staggered entrance on the recent list (one shot
                        // per mount: pull-to-refresh never replays it).
                        return EntranceItem(
                          index: i,
                          child: PressableScale(
                            child: FileListItem(
                              file: file,
                              onTap: () {
                                // Both files and folders use the shared
                                // details/action sheet, matching the Files
                                // tab. A folder's primary action is Open
                                // Folder, so navigation stays explicit and
                                // the same Rename/Delete actions remain
                                // available.
                                showFileDetailsSheet(
                                  context,
                                  file,
                                  onChanged: _refreshData,
                                  onOpenFolder: file.isFolder
                                      ? () {
                                          if (!mounted) return;

                                          Navigator.of(context).push(
                                            MaterialPageRoute(
                                              builder: (_) => FileBrowserScreen(
                                                directoryPath: file.path,
                                                displayName: file.name,
                                              ),
                                            ),
                                          );
                                        }
                                      : null,
                                );
                              },
                            ),
                          ),
                        );
                      },
                    );
                  },
                ),

                const SizedBox(height: 24),

                // =========================================================
                // SECURITY BANNER
                // =========================================================

                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: AppColors.divider,
                    ),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: AppColors.background,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Icon(
                          LucideIcons.lock,
                          color: AppColors.accent,
                          size: 20,
                        ),
                      ),
                      const SizedBox(width: 12),
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Your files are protected',
                              style: TextStyle(
                                color: AppColors.textPrimary,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            SizedBox(height: 3),
                            Text(
                              'Your files stay on your connected device.',
                              style: TextStyle(
                                color: AppColors.textSecondary,
                                fontSize: 11,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _openCategory(String category) async {
    try {
      final result = await ApiService.fetchAllowedFoldersResult();

      if (kDebugMode) {
        print('QUICK ACCESS ALLOWED FOLDERS: $result');
      }

      if (!mounted) return;

      if (result.isFailure) {
        AppSnackBar.error(
          ScaffoldMessenger.of(context),
          result.failure!.message,
        );
        return;
      }

      final folders = result.data ?? <Map<String, dynamic>>[];

      // "Other files" opens the main file browser.
      if (category == 'Other files') {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => const FileBrowserScreen(
              embedded: false,
            ),
          ),
        );
        return;
      }

      Map<String, dynamic>? folder;

      for (final item in folders) {
        final alias = (item['alias'] ?? '').toString();
        final itemPath = (item['path'] ?? '').toString();

        // The folder alias is free-form text the user typed when
        // adding the folder (e.g. "root" or "picture"), so it cannot be
        // relied on to match the Quick Access category labels
        // ("Documents", "Pictures", "Videos"). Fall back to the terminal
        // segment of the canonical absolute path, which is the real
        // folder name on disk and matches the same value the Files tab
        // resolves through is_path_allowed().
        final segments =
            itemPath.split(RegExp(r'[\\/]')).where((s) => s.isNotEmpty);
        final folderName = segments.isEmpty ? '' : segments.last;

        if (alias.toLowerCase() == category.toLowerCase() ||
            folderName.toLowerCase() == category.toLowerCase()) {
          folder = item;
          break;
        }
      }

      if (folder == null) {
        AppSnackBar.error(
          ScaffoldMessenger.of(context),
          '$category folder was not found in Allowed Folders.',
        );
        return;
      }

      final path = (folder['path'] ?? '').toString();
      if (path.isEmpty) {
        AppSnackBar.error(
          ScaffoldMessenger.of(context),
          '$category folder has no valid path.',
        );
        return;
      }

      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => FileBrowserScreen(
            embedded: false,
            directoryPath: path,
            displayName: category,
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;

      AppSnackBar.error(
        ScaffoldMessenger.of(context),
        'Unable to open $category.',
      );
    }
  }
}

// =============================================================
// DASHBOARD CARD
// =============================================================

class _DashboardCard extends StatelessWidget {
  final Widget child;

  const _DashboardCard({
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: AppColors.divider,
        ),
      ),
      child: child,
    );
  }
}

// =============================================================
// SECTION TITLE
// =============================================================

class _SectionTitle extends StatelessWidget {
  final String title;

  const _SectionTitle({
    required this.title,
  });

  @override
  Widget build(BuildContext context) {
    return Text(
      title,
      style: const TextStyle(
        color: AppColors.textPrimary,
        fontSize: 15,
        fontWeight: FontWeight.w600,
      ),
    );
  }
}

// =============================================================
// CONNECTION METHOD TILE
// =============================================================

class _ConnectionMethodTile extends StatelessWidget {
  final ConnectionMethod method;

  const _ConnectionMethodTile({
    required this.method,
  });

  @override
  Widget build(BuildContext context) {
    final label = ApiService.manualMethodLabel(method);
    final icon = ApiService.manualMethodIcon(method);

    return ValueListenableBuilder<ManualConnectionState>(
      valueListenable: _notifierFor(method),
      builder: (context, state, _) {
        // The tile's green state is not an attempt outcome: it is true only
        // while ApiService says this method is the live transport. A dead
        // link therefore cannot leave a tile green, and a failed re-tap of
        // the live transport cannot turn it red. The notifier still owns
        // the in-flight and failure detail.
        final isLive = ApiService.isConnected &&
            ApiService.activeConnectionMethod == method;
        final isConnecting =
            state.status == ManualConnectionStatus.connecting;
        final isConnected = isLive && !isConnecting;
        final isFailed = !isLive &&
            !isConnecting &&
            state.status == ManualConnectionStatus.failed;
        final isUnavailable = !isLive &&
            !isConnecting &&
            state.status == ManualConnectionStatus.unavailable;

        final Color borderColor;
        final Color iconColor;
        final Color textColor;
        final Color statusColor;
        final String statusText;

        if (isConnected) {
          borderColor = AppColors.success;
          iconColor = AppColors.success;
          textColor = AppColors.textPrimary;
          statusColor = AppColors.success;
          statusText =
              state.detail != null ? '${state.detail!}ms' : 'Connected';
        } else if (isConnecting) {
          borderColor = AppColors.accent;
          iconColor = AppColors.accent;
          textColor = AppColors.textPrimary;
          statusColor = AppColors.accent;
          statusText = 'Connecting…';
        } else if (isFailed) {
          borderColor = AppColors.danger;
          iconColor = AppColors.danger;
          textColor = AppColors.textPrimary;
          statusColor = AppColors.danger;
          statusText = 'Failed';
        } else if (isUnavailable) {
          borderColor = AppColors.textTertiary;
          iconColor = AppColors.textTertiary;
          textColor = AppColors.textTertiary;
          statusColor = AppColors.textTertiary;
          statusText = 'Unavailable';
        } else {
          borderColor = AppColors.divider;
          iconColor = AppColors.textTertiary;
          textColor = AppColors.textSecondary;
          statusColor = AppColors.textTertiary;
          statusText = 'Available';
        }

        return InkWell(
          onTap: ApiService.manualSwitchInProgress
              ? null
              : () async {
                  // Remote methods require Premium; gate client-side so the
                  // user hears it immediately instead of waiting for the
                  // backend to refuse the relay session or tunnel URL.
                  if (method == ConnectionMethod.relay ||
                      method == ConnectionMethod.quickTunnel) {
                    if (ApiService.subscriptionPlan.toUpperCase() !=
                        'PREMIUM') {
                      if (!context.mounted) return;
                      AppSnackBar.error(
                        ScaffoldMessenger.of(context),
                        'Remote access requires Premium. '
                        'Upgrade your plan to use Remote connections.',
                      );
                      return;
                    }
                  }
                  // Package D app defect 2: the connect rows could
                  // only run a health check, so on a phone that has
                  // never paired they led nowhere - the attempt was
                  // guaranteed to fail and left no way to reach
                  // pairing. With no laptop credential, open pairing
                  // instead of running an attempt that cannot succeed.
                  // A signed-out account cannot pair (the laptop and
                  // the online backend both refuse), so an offline
                  // account keeps the old path and its own message.
                  if (!ApiService.hasLaptopToken && ApiService.hasOnlineToken) {
                    if (!context.mounted) return;
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const PairDeviceScreen(
                          reason: 'This phone has not paired with a laptop '
                              'yet. Pair it to connect to your files.',
                        ),
                      ),
                    );
                    return;
                  }
                  await ApiService.selectConnectionMethod(method);
                },
          borderRadius: BorderRadius.circular(12),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 12,
            ),
            decoration: BoxDecoration(
              color: isConnected
                  ? AppColors.success.withValues(alpha: 0.10)
                  : AppColors.surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: borderColor,
                width: isConnected ? 2 : 1,
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color:
                        isConnected ? AppColors.success : AppColors.background,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    icon,
                    color: isConnected ? AppColors.onAccent : iconColor,
                    size: 18,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            label,
                            style: TextStyle(
                              color: textColor,
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 8),
                          if (isConnecting)
                            const SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: AppColors.accent,
                              ),
                            )
                          else if (isConnected)
                            const Icon(
                              LucideIcons.checkCircle,
                              color: AppColors.success,
                              size: 14,
                            )
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        statusText,
                        style: TextStyle(
                          color: statusColor,
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      if (isFailed && ApiService.lanFailure != null
                          ? method == ConnectionMethod.lan
                          : isFailed && ApiService.relayFailure != null
                              ? method == ConnectionMethod.relay
                              : isFailed &&
                                      ApiService.quickTunnelFailure != null
                                  ? method == ConnectionMethod.quickTunnel
                                  : false)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            _failureFor(method) ?? '',
                            style: const TextStyle(
                              color: AppColors.danger,
                              fontSize: 10,
                              fontStyle: FontStyle.italic,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (!isConnecting && !isConnected)
                  Icon(
                    LucideIcons.chevronRight,
                    color: AppColors.textTertiary,
                    size: 16,
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  ValueNotifier<ManualConnectionState> _notifierFor(
    ConnectionMethod method,
  ) {
    switch (method) {
      case ConnectionMethod.lan:
        return ApiService.manualLanState;
      case ConnectionMethod.relay:
        return ApiService.manualRelayState;
      case ConnectionMethod.quickTunnel:
        return ApiService.manualQuickTunnelState;
    }
  }

  String? _failureFor(ConnectionMethod method) {
    switch (method) {
      case ConnectionMethod.lan:
        return ApiService.lanFailure;
      case ConnectionMethod.relay:
        return ApiService.relayFailure;
      case ConnectionMethod.quickTunnel:
        return ApiService.quickTunnelFailure;
    }
  }
}

// =============================================================
// QUICK ACCESS CARD
// =============================================================

class _QuickAccessCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final VoidCallback onTap;

  const _QuickAccessCard({
    required this.icon,
    required this.title,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: AppColors.divider,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: AppColors.background,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(
                icon,
                color: AppColors.accent,
                size: 20,
              ),
            ),
            const SizedBox(height: 9),
            Text(
              title,
              style: const TextStyle(
                color: AppColors.textPrimary,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// =============================================================
// SKELETON
// =============================================================

class ContainerSkeleton extends StatelessWidget {
  final double height;

  const ContainerSkeleton({
    super.key,
    required this.height,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      height: height,
      decoration: BoxDecoration(
        color: AppColors.surface.withAlpha(128),
        borderRadius: BorderRadius.circular(
          AppRadius.lg,
        ),
      ),
    );
  }
}

// =============================================================
// SYSTEM INFO HELPERS
// =============================================================

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}

// =============================================================
// SYSTEM INFO CARD
// =============================================================

class _SystemInfoCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final List<Widget> children;

  const _SystemInfoCard({
    required this.icon,
    required this.title,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: AppColors.divider,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: AppColors.background,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  icon,
                  color: AppColors.accent,
                  size: 18,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                title,
                style: const TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          ...children,
        ],
      ),
    );
  }
}

// =============================================================
// SYSTEM INFO ROW
// =============================================================

class _SystemInfoRow extends StatelessWidget {
  final String label;
  final String value;
  final Widget? trailing;

  const _SystemInfoRow({
    required this.label,
    required this.value,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            flex: 2,
            child: Text(
              label,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
              ),
            ),
          ),
          Expanded(
            flex: 3,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (trailing != null) ...[
                  SizedBox(
                    width: 80,
                    child: trailing!,
                  ),
                  const SizedBox(width: 8),
                ],
                Text(
                  value,
                  style: const TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                  textAlign: TextAlign.end,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// =============================================================
// SYSTEM INFO ERROR CARD
// =============================================================

class _SystemInfoErrorCard extends StatelessWidget {
  final String? message;

  const _SystemInfoErrorCard({
    this.message,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: AppColors.divider,
        ),
      ),
      child: Column(
        children: [
          Icon(
            LucideIcons.alertTriangle,
            color: Colors.redAccent,
            size: 32,
          ),
          const SizedBox(height: 12),
          Text(
            'Unable to load system information',
            style: const TextStyle(
              color: AppColors.textPrimary,
              fontSize: 14,
              fontWeight: FontWeight.w500,
            ),
            textAlign: TextAlign.center,
          ),
          if (message != null) ...[
            const SizedBox(height: 8),
            Text(
              message!,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ],
      ),
    );
  }
}
