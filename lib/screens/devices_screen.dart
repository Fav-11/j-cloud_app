// lib/screens/devices_screen.dart

import 'package:flutter/material.dart';

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../services/online_service.dart';

import '../theme/app_colors.dart';

import '../theme/app_tokens.dart';

import '../widgets/app_snack_bar.dart';

import '../widgets/entrance_item.dart';

import '../widgets/delayed_spinner.dart';

/// Device management (P5 #19).

///

/// Lists every laptop registered to the account and lets the user

/// revoke one. Revocation is online-side only: the laptop drops its

/// sessions on its next device-status check. Devices live on the

/// Online Backend, so this screen uses the phone ACCOUNT session.

class DevicesScreen extends StatefulWidget {

  const DevicesScreen({super.key});

  @override

  State<DevicesScreen> createState() => _DevicesScreenState();

}

class _DevicesScreenState extends State<DevicesScreen> {

  bool _loading = true;

  List<dynamic> _devices = <dynamic>[];

  // D06 (Batch 4b): why the list could not load, or null.

  String? _loadError;

  @override

  void initState() {

    super.initState();

    _load();

  }

  Future<void> _load() async {

    setState(() {

      _loading = true;

    });

    final result = await OnlineService.fetchDevicesResult();

    if (!mounted) return;

    setState(() {

      _devices = result.orElse(<dynamic>[]);

      _loadError = result.failure?.message;

      _loading = false;

    });

  }

  Future<void> _revoke(Map<String, dynamic> device) async {

    final deviceId = device['device_id']?.toString() ?? '';

    final name = device['device_name']?.toString() ?? 'This laptop';

    if (deviceId.isEmpty) return;

    // Captured before any await. Reaching for ScaffoldMessenger.of(context)

    // after the confirmation dialog and the revoke request have both

    // completed crosses two async gaps, and the screen can be gone by

    // then. This is the D40 site the analyzer flagged at 83:44.

    final messenger = ScaffoldMessenger.of(context);

    final confirmed = await showDialog<bool>(

      context: context,

      builder: (dialogContext) => AlertDialog(

        backgroundColor: AppColors.surface,

        title: const Text(

          'Revoke laptop?',

          style: TextStyle(color: AppColors.textPrimary),

        ),

        content: Text(

          '"$name" will no longer be able to connect to your account. '

          'You can pair it again later.',

          style: const TextStyle(color: AppColors.textSecondary),

        ),

        actions: [

          TextButton(

            onPressed: () => Navigator.pop(dialogContext, false),

            child: const Text('Cancel'),

          ),

          TextButton(

            onPressed: () => Navigator.pop(dialogContext, true),

            child: const Text(

              'Revoke',

              style: TextStyle(color: AppColors.danger),

            ),

          ),

        ],

      ),

    );

    if (confirmed != true) return;

    final result = await OnlineService.revokeDeviceResult(deviceId);

    final ok = result.isSuccess;

    if (!mounted) return;

    if (ok) {

      AppSnackBar.success(messenger, 'Laptop revoked');

    } else {

      AppSnackBar.error(

        messenger,

        result.failure?.message ?? 'Could not revoke laptop',

      );

    }

    if (ok) {

      _load();

    }

  }

  String _statusLabel(dynamic status) {

    final s = status?.toString().toLowerCase() ?? '';

    if (s == 'active') return 'Active';

    if (s == 'revoked') return 'Revoked';

    return s.isEmpty ? 'Unknown' : s;

  }

  Color _statusColor(dynamic status) {

    final s = status?.toString().toLowerCase() ?? '';

    if (s == 'active') return AppColors.success;

    if (s == 'revoked') return AppColors.danger;

    return AppColors.textTertiary;

  }

  Widget _buildDeviceCard(Map<String, dynamic> device) {

    final name = device['device_name']?.toString() ?? 'Laptop';

    final localIp = device['local_ip']?.toString() ?? '';

    final status = device['status'];

    final isRevoked = status?.toString().toLowerCase() == 'revoked';

    return Container(

      margin: const EdgeInsets.only(bottom: AppSpacing.md),

      padding: const EdgeInsets.all(AppSpacing.md),

      decoration: BoxDecoration(

        color: AppColors.surface,

        borderRadius: BorderRadius.circular(AppRadius.lg),

        border: Border.all(color: AppColors.divider),

      ),

      child: Row(

        children: [

          const Icon(

            LucideIcons.laptop,

            color: AppColors.accent,

            size: 24,

          ),

          const SizedBox(width: AppSpacing.md),

          Expanded(

            child: Column(

              crossAxisAlignment: CrossAxisAlignment.start,

              children: [

                Text(

                  name,

                  maxLines: 1,

                  overflow: TextOverflow.ellipsis,

                  style: const TextStyle(

                    color: AppColors.textPrimary,

                    fontSize: 14,

                    fontWeight: FontWeight.w600,

                  ),

                ),

                const SizedBox(height: 4),

                Row(

                  children: [

                    Container(

                        width: 7,

                        height: 7,

                        decoration: BoxDecoration(

                          color: _statusColor(status),

                          shape: BoxShape.circle,

                        ),

                      ),

                    const SizedBox(width: 6),

                    Flexible(

                      child: Text(

                        _statusLabel(status),

                        maxLines: 1,

                        overflow: TextOverflow.ellipsis,

                        style: const TextStyle(

                          color: AppColors.textSecondary,

                          fontSize: 12,

                        ),

                      ),

                    ),                    if (localIp.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '· $localIp',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: AppColors.textTertiary,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ],

                  ],

                ),

              ],

            ),

          ),

          if (!isRevoked)

            IconButton(

              tooltip: 'Revoke',

              icon: const Icon(

                LucideIcons.unlink,

                color: AppColors.danger,

                size: 20,

              ),

              onPressed: () => _revoke(device),

            ),

        ],

      ),

    );

  }

  @override

  Widget build(BuildContext context) {

    return Scaffold(

      backgroundColor: AppColors.background,

      appBar: AppBar(

        backgroundColor: AppColors.background,

        elevation: 0,

        title: const Text('Devices'),

      ),

      body: _loading

          // DelayedSpinner: a load that finishes instantly shows

          // nothing at all instead of a spinner flash.

          ? const Center(child: DelayedSpinner())

          : RefreshIndicator(

              onRefresh: _load,

              color: AppColors.accent,

              child: ListView(

                padding: const EdgeInsets.all(AppSpacing.xl),

                children: [

                  if (_loadError != null)

                    Padding(

                      padding: const EdgeInsets.symmetric(vertical: 48),

                      child: Column(

                        children: [

                          Text(

                            _loadError!,

                            textAlign: TextAlign.center,

                            style: const TextStyle(color: AppColors.danger),

                          ),

                          const SizedBox(height: AppSpacing.md),

                          TextButton(

                            onPressed: _load,

                            child: const Text('Try again'),

                          ),

                        ],

                      ),

                    )

                  else if (_devices.isEmpty)

                    const Padding(

                      padding: EdgeInsets.symmetric(vertical: 48),

                      child: Center(

                        child: EntranceItem(

                          index: 0,

                          child: Text(

                            'No laptops registered to your account yet.',

                            style: TextStyle(color: AppColors.textSecondary),

                          ),

                        ),

                      ),

                    )

                  else

                    // whereType filters non-map entries (as the old `is`

                    // guard did); toList materialises it so asMap can

                    // pair each card with its stagger index.

                    for (final entry in _devices

                        .whereType<Map<String, dynamic>>()

                        .toList()

                        .asMap()

                        .entries)

                      // Staggered entrance on the device cards (capped

                      // by AppMotion; replays only after a refresh

                      // because _load rebuilds the whole list).

                      EntranceItem(

                        index: entry.key,

                        child: _buildDeviceCard(entry.value),

                      ),

                ],

              ),

            ),

    );

  }

}
