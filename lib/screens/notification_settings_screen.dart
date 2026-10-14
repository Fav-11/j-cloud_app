import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../services/notification_service.dart';
import '../theme/app_colors.dart';

class NotificationSettingsScreen extends StatefulWidget {
  const NotificationSettingsScreen({super.key});

  @override
  State<NotificationSettingsScreen> createState() =>
      _NotificationSettingsScreenState();
}

class _NotificationSettingsScreenState extends State<NotificationSettingsScreen> {
  final _service = NotificationService.instance;
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    try {
      await action();
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(const SnackBar(
          content: Text('Could not save notification settings. Please try again.'),
        ));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void initState() {
    super.initState();
    _runRefresh();
  }

  Future<void> _runRefresh() async {
    await _service.refreshPermission();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.background,
        title: const Text('Notifications'),
      ),
      body: AnimatedBuilder(
        animation: _service,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.all(20),
          children: [
            const Text(
              'Receive completion alerts and confirmed connection changes. '
              'Notifications do not include filenames or folder paths.',
              style: TextStyle(color: AppColors.textSecondary),
            ),
            const SizedBox(height: 16),
            SwitchListTile(
              secondary: const Icon(LucideIcons.bell, color: AppColors.accent),
              title: const Text('Enable notifications'),
              subtitle: Text(!_service.supported
                  ? 'This batch supports Android only.'
                  : (!_service.ready
                      ? 'Notifications could not be initialized.'
                      : (_service.allowedByAndroid
                          ? 'Android permits notifications.'
                          : 'Android permission is needed.'))),
              value: _service.enabled,
              onChanged: !_service.ready || _busy ? null : (value) {
                _run(() async { await _service.setEnabled(value); });
              },
            ),
            SwitchListTile(
              title: const Text('Transfer completion'),
              subtitle: const Text('Confirmed uploads, downloads and new cloud saves'),
              value: _service.transfers,
              onChanged: !_service.enabled || _busy ? null : (value) {
                _run(() => _service.setTransfers(value));
              },
            ),
            SwitchListTile(
              title: const Text('Laptop connection changes'),
              subtitle: const Text('Observed while the app is active; brief changes are debounced'),
              value: _service.connectionAlerts,
              onChanged: !_service.enabled || _busy ? null : (value) {
                _run(() => _service.setConnectionAlerts(value));
              },
            ),
            const SizedBox(height: 12),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.accent,
                foregroundColor: Colors.black,
              ),
              icon: const Icon(LucideIcons.bellRing),
              label: const Text('Send a test notification'),
              onPressed: !_service.enabled || !_service.allowedByAndroid || _busy
                  ? null : () => _run(_service.testNotification),
            ),
            if (_service.error != null) ...[
              const SizedBox(height: 12),
              Text(_service.error!, style: const TextStyle(color: AppColors.danger)),
            ],
            const SizedBox(height: 24),
            const Divider(),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(LucideIcons.cloud, color: AppColors.accent),
              title: const Text('Firebase setup'),
              subtitle: Text(_service.firebaseReady
                  ? 'Firebase initialized. Server-origin push is not enabled yet.'
                  : 'Firebase initialization unavailable. Local alerts can still work.'),
            ),
            const Text(
              'Closed-app push requires the next backend batch. This batch does '
              'not keep phone transfers alive after process termination, and '
              'does not alert again for restored cloud-save history.\n\n'
              'The first connection check is a baseline, not a startup alert. '
              'Subsequent confirmed changes settle for 10 seconds before alerting. '
              'Detection also depends on the existing connection-check interval.',
              style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }
}
