import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../services/api_service.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import 'app_snack_bar.dart';

/// Settings tile that asks the paired laptop to restart its J-Cloud
/// server, then follows the restart to a healthy server.
class RestartLaptopServerTile extends StatefulWidget {
  const RestartLaptopServerTile({super.key});

  @override
  State<RestartLaptopServerTile> createState() =>
      _RestartLaptopServerTileState();
}

class _RestartLaptopServerTileState extends State<RestartLaptopServerTile> {
  bool _restarting = false;

  Future<void> _confirmAndRestart() async {
    if (_restarting) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text(
          'Restart laptop server?',
          style: TextStyle(color: AppColors.textPrimary),
        ),
        content: const Text(
          'The laptop will stop and start its J-Cloud server. '
          'Transfers that are running may be interrupted. '
          'This takes up to a minute.',
          style: TextStyle(color: AppColors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Restart'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    if (!ApiService.isConnected) {
      AppSnackBar.error(
        ScaffoldMessenger.of(context),
        'Connect to your laptop before restarting it.',
      );
      return;
    }

    setState(() => _restarting = true);

    final result = await ApiService.restartLaptopServer();

    if (!mounted) return;

    if (result.isFailure) {
      setState(() => _restarting = false);

      AppSnackBar.error(
        ScaffoldMessenger.of(context),
        result.failure!.message,
      );
      return;
    }

    final healthy = await ApiService.waitForLaptopRestart();

    if (!mounted) return;

    setState(() => _restarting = false);

    final messenger = ScaffoldMessenger.of(context);

    if (healthy) {
      AppSnackBar.success(messenger, 'Laptop server restarted.');
    } else {
      AppSnackBar.error(
        messenger,
        'The laptop did not answer after the restart. '
        'Check it and try again.',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.surface,
      clipBehavior: Clip.hardEdge,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.lg),
        side: const BorderSide(color: AppColors.divider),
      ),
      child: ListTile(
        leading: const Icon(LucideIcons.refreshCw, color: AppColors.accent),
        title: const Text(
          'Restart laptop server',
          style: TextStyle(color: AppColors.textPrimary),
        ),
        subtitle: Text(
          _restarting
              ? 'Restarting... this can take up to a minute.'
              : 'Stop and start the J-Cloud server on your laptop.',
          style: const TextStyle(
            color: AppColors.textSecondary,
            fontSize: 12,
          ),
        ),
        trailing: _restarting
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: AppColors.accent,
                ),
              )
            : const Icon(
                LucideIcons.chevronRight,
                color: AppColors.textSecondary,
              ),
        onTap: _restarting ? null : _confirmAndRestart,
      ),
    );
  }
}
