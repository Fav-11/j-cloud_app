import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../services/notification_service.dart';
import '../services/push_notification_service.dart';
import '../services/online_service.dart';
import '../services/api_service.dart';
import '../theme/app_colors.dart';
import '../widgets/app_snack_bar.dart';

class NotificationSettingsScreen extends StatefulWidget {
  const NotificationSettingsScreen({super.key});

  @override
  State<NotificationSettingsScreen> createState() =>
      _NotificationSettingsScreenState();
}

class _NotificationSettingsScreenState extends State<NotificationSettingsScreen> {
  final _service = NotificationService.instance;
  bool _busy = false;
  bool _senderVerified = false;
  String? _senderMessage;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    try {
      await action();
    } catch (_) {
      if (mounted) {
        AppSnackBar.error(
          messenger,
          'Could not save notification settings. Please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _checkOnlineSender() async {
    final epoch = ApiService.notificationSessionChanges.value;
    final result = await OnlineService.fetchNotificationSenderStatusResult();
    if (!mounted || epoch != ApiService.notificationSessionChanges.value) {
      return;
    }
    final data = result.data;
    final verified = result.isSuccess && data != null &&
        data['code'] == 'sender_preflight_passed' &&
        data['configured'] == true && data['google_authorized'] == true &&
        data['send_permission'] == true;
    const messages = <String, String>{
      'sender_preflight_passed': 'Online sender verified. Phone push delivery is not tested yet.',
      'not_configured': 'Sender variables are not available in the running backend.',
      'project_mismatch': 'The online sender configuration has a project mismatch.',
      'invalid_configuration': 'The online sender configuration could not be read safely.',
      'dependency_unavailable': 'The running backend is missing its sender dependency.',
      'google_authorization_failed': 'The hosted sender could not authorize with Google.',
      'permission_check_unavailable': 'Google authorization passed, but the permission check is unavailable.',
      'send_permission_missing': 'The hosted sender lacks messaging-send permission.',
      'check_in_progress': 'Another sender check is running. Try again shortly.',
      'sender_check_unavailable': 'The online sender check is currently unavailable.',
    };
    final message = result.isSuccess && data != null
        ? (messages[data['code']] ?? 'The backend returned an unrecognized sender result.')
        : (result.failure?.message ?? 'Could not check the online sender.');
    setState(() {
      _senderVerified = verified;
      _senderMessage = message;
    });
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
        animation: Listenable.merge([_service, PushNotificationService.instance]),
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
                _run(() async {
                  if (await _service.setEnabled(value) && !value) {
                    await PushNotificationService.instance.disable();
                  }
                });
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
              label: const Text('Send a local test notification'),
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
                  ? 'Firebase initialized. Register this phone below for private push tests.'
                  : 'Firebase initialization unavailable. Local alerts can still work.'),
            ),
            OutlinedButton.icon(
              icon: const Icon(LucideIcons.cloud, color: AppColors.accent),
              label: const Text('Check online Firebase sender'),
              onPressed: _busy ? null : () => _run(_checkOnlineSender),
            ),
            if (_senderMessage != null) ...[
              const SizedBox(height: 8),
              Text(_senderMessage!, style: TextStyle(
                color: _senderVerified ? AppColors.success : AppColors.textSecondary,
              )),
            ],
            const SizedBox(height: 16),
            const Text('Private online push — B1'),
            const SizedBox(height: 8),
            Text(PushNotificationService.instance.message,
                style: const TextStyle(color: AppColors.textSecondary)),
            OutlinedButton(
              onPressed: _busy || PushNotificationService.instance.busy ||
                  !_service.enabled || !_service.allowedByAndroid ? null :
                  () => _run(PushNotificationService.instance.enroll),
              child: const Text('Register this phone for push'),
            ),
            OutlinedButton(
              onPressed: _busy || PushNotificationService.instance.busy ? null :
                  () => _run(() => PushNotificationService.instance.test()),
              child: const Text('Send private online test now'),
            ),
            OutlinedButton(
              onPressed: _busy || PushNotificationService.instance.busy ? null :
                  () => _run(() => PushNotificationService.instance.test(delayed: true)),
              child: const Text('Test in background — 15 seconds'),
            ),
            OutlinedButton(
              onPressed: _busy || PushNotificationService.instance.busy ? null :
                  () => _run(PushNotificationService.instance.disable),
              child: const Text('Disable phone push'),
            ),
            OutlinedButton(
              onPressed: _busy || PushNotificationService.instance.busy ? null :
                  () => _run(PushNotificationService.instance.checkStatus),
              child: const Text('Check latest online test'),
            ),
            const SizedBox(height: 12),
            const Text(
              'B1 provides manual data-only push tests, not automatic business events. '
              'Expired account authorization suppresses background tests until the app is reopened. '
              'It does not keep transfers alive after process termination, and '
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
