// lib/screens/devices_screen.dart

import 'package:flutter/material.dart';

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../services/online_service.dart';

import '../services/phone_device_identity.dart';

import '../services/api_service.dart';

import '../theme/app_colors.dart';

import '../theme/app_tokens.dart';

import '../widgets/app_snack_bar.dart';

import '../widgets/entrance_item.dart';

import '../widgets/delayed_spinner.dart';

/// True when a device row is the account's own phone.
///
/// E-6 Option A (Stage 3): the backend reports the row's class (`phone` or
/// `laptop`) once migration 0016 is applied and the client declares its type.
/// An older backend that sends no type has only ever registered laptops, so
/// laptop stays the default, and any value the client does not recognise is
/// treated as a laptop rather than the phone.
bool deviceRowIsPhone(Map<String, dynamic> device) {
  return device['device_type']?.toString().toLowerCase() == 'phone';
}

/// The row's display name: the registered device name when the backend sends
/// one, otherwise the class the row reported.
String deviceRowName(Map<String, dynamic> device) {
  return device['device_name']?.toString() ??
      (deviceRowIsPhone(device) ? 'Phone' : 'Laptop');
}

/// The row's icon: the phone is drawn as a phone, never as a laptop.
IconData deviceRowIcon(Map<String, dynamic> device) {
  return deviceRowIsPhone(device)
      ? LucideIcons.smartphone
      : LucideIcons.laptop;
}

/// Device management (P5 #19).
///

/// Lists every device registered to the account - the laptops and

/// the account's own phone - and lets the user revoke one. Revocation
/// is online-side only: the laptop drops its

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

  /// This phone's own registered device id in the Online Backend, or
  /// null when this account has never registered one here. The batch
  /// revoke excludes it: "revoke the others" must never include the
  /// phone the user is holding.
  String? _ownDeviceId;

  @override

  void initState() {

    super.initState();

    _loadOwnDeviceId();

    _load();

  }

  /// Reads this phone's registered device id for the signed-in account.
  ///
  /// A null result is honest: it is not a device id that can be
  /// excluded, so the batch action stays hidden rather than guessing
  /// and revoking the phone itself.
  Future<void> _loadOwnDeviceId() async {
    final accountId = await ApiService.currentAccountId();

    final own =
        accountId == null ? null : await PhoneDeviceIdentity.read(accountId);

    if (!mounted) return;

    setState(() {
      _ownDeviceId = (own == null || own.isEmpty) ? null : own;
    });
  }

  /// Active rows that are NOT this phone: the batch revoke's selection.
  List<Map<String, dynamic>> get _otherActiveDevices {
    final own = _ownDeviceId;

    if (own == null) return const <Map<String, dynamic>>[];

    return _devices
        .whereType<Map<String, dynamic>>()
        .where(
          (device) =>
              device['status']?.toString().toLowerCase() != 'revoked' &&
              device['device_id']?.toString() != own,
        )
        .toList();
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

    // Same class awareness as the row itself: the fallback names the
    // class the row reported, so the dialog never calls the account's
    // own phone "this laptop".
    final name = deviceRowName(device);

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

          'Revoke device?',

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

      AppSnackBar.success(messenger, 'Device revoked');

    } else {

      AppSnackBar.error(

        messenger,

        result.failure?.message ?? 'Could not revoke device',

      );

    }

    if (ok) {

      _load();

    }

  }

  /// Revokes every other active device in ONE call. Single call, not
  /// a loop: the backend answers whole-or-nothing, so a partial
  /// revocation (one device left active with a live relay session) is
  /// impossible by construction.
  ///
  /// The batch path is used only when this phone's own device id is
  /// known, so the selection can exclude it. When it is not known the
  /// user still has the per-row revoke, exactly as before.
  Future<void> _revokeOtherDevices() async {
    final others = _otherActiveDevices;

    final own = _ownDeviceId;

    if (others.isEmpty || own == null) return;

    final ids =
        others.map((d) => d['device_id']?.toString() ?? '').toList();

    final names = others.map(deviceRowName).toList();

    // Captured before any await (the D40 pattern _revoke documents).
    final messenger = ScaffoldMessenger.of(context);

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text(
          'Revoke other devices?',
          style: TextStyle(color: AppColors.textPrimary),
        ),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${ids.length} other '
                '${ids.length == 1 ? 'device' : 'devices'} will no longer '
                'be able to connect to your account. '
                'You can pair them again later. '
                'This phone is not affected.',
                style: const TextStyle(color: AppColors.textSecondary),
              ),
              const SizedBox(height: AppSpacing.md),
              for (final name in names)
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text(
                    '· $name',
                    style: const TextStyle(color: AppColors.textTertiary),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(
              'Revoke',
              style: TextStyle(color: AppColors.danger),
            ),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    final result = await OnlineService.revokeDevicesBatchResult(ids);

    final ok = result.isSuccess;

    if (!mounted) return;

    if (ok) {
      final revoked = result.orElse(
        const DeviceRevokeBatchResult(revoked: [], alreadyRevoked: []),
      );

      final total = revoked.total;

      AppSnackBar.success(
        messenger,
        total == 0
            ? 'Those devices were already revoked'
            : '$total ${total == 1 ? 'device' : 'devices'} revoked',
      );
    } else {
      AppSnackBar.error(
        messenger,
        result.failure?.message ?? 'Could not revoke the devices',
      );
    }

    // Either way, re-read: even a failure may have revoked some rows
    // server-side, and the honest state is the backend's.
    _load();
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
    // E-6 Option A: the backend reports the row's class (`phone` or
    // `laptop`); an older backend that does not send it has only ever
    // registered laptops, so laptop stays the default. The row must not
    // be drawn or named as a laptop when it is the account's phone.
    final name = deviceRowName(device);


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

          Icon(

            deviceRowIcon(device),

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

      backgroundColor: AppColors.background,      appBar: AppBar(
        backgroundColor: AppColors.background,
        elevation: 0,
        title: const Text('Devices'),
        actions: [
          // Only when this phone's own device id is known and at least
          // one other active device exists: the batch selection must be
          // able to exclude this phone, so it can never be revoked by
          // its own action.
          if (!_loading && _otherActiveDevices.isNotEmpty)
            TextButton(
              onPressed: _revokeOtherDevices,
              child: const Text('Revoke others'),
            ),
        ],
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

                            'No devices registered to your account yet.',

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
