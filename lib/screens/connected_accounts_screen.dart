// lib/screens/connected_accounts_screen.dart
//
// F10 Phase 3. Settings → Connected accounts.
//
// Connect    = sign in to the cloud so J-Cloud can start cloud saves.
// Disconnect = cancel this cloud's running saves, remove J-Cloud's
//              access where the cloud allows it (Google yes; Microsoft
//              only from the user's Microsoft account page), and forget
//              the sign-in on this phone. Files already saved in the
//              cloud are never deleted.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../widgets/brand_icon.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/api_service.dart';
import '../services/cloud/cloud_save_records.dart';
import '../services/cloud/cloud_source.dart';
import '../services/cloud/google_drive_service.dart';
import '../services/cloud/onedrive_service.dart';
import '../services/transfer_manager.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../widgets/app_snack_bar.dart';

/// Microsoft's page where a personal account removes app permissions.
const String _microsoftAppsPage = 'https://account.live.com/consent/Manage';

class _CloudAccount {
  const _CloudAccount({
    required this.provider,
    required this.name,
    required this.icon,
  });

  /// The laptop's provider name: 'google_drive' or 'onedrive'.
  final String provider;
  final String name;
  final Widget icon;

  bool get isGoogle => provider == 'google_drive';

  Future<bool> isSignedIn() => isGoogle
      ? GoogleDriveService.instance.isSignedIn()
      : OneDriveService.instance.isSignedIn();

  Future<String?> email() => isGoogle
      ? GoogleDriveService.instance.accountEmail()
      : OneDriveService.instance.accountEmail();

  Future<void> connect() => isGoogle
      ? GoogleDriveService.instance.ensureSignedIn()
      : OneDriveService.instance.ensureSignedIn();
}

const List<_CloudAccount> _accounts = <_CloudAccount>[
  _CloudAccount(
    provider: 'google_drive',
    name: 'Google Drive',
    icon: BrandIcon(brand: AppBrand.googleDrive),
  ),
  _CloudAccount(
    provider: 'onedrive',
    name: 'OneDrive',
    icon: BrandIcon(brand: AppBrand.oneDrive),
  ),
];

/// Signed-in state of one cloud, as shown in the list.
class _AccountState {
  const _AccountState({required this.connected, this.email});

  final bool connected;
  final String? email;
}

Future<_AccountState> _readState(_CloudAccount account) async {
  try {
    final connected = await account.isSignedIn();
    if (!connected) return const _AccountState(connected: false);
    return _AccountState(connected: true, email: await account.email());
  } catch (_) {
    return const _AccountState(connected: false);
  }
}

const TextStyle _titleStyle = TextStyle(color: AppColors.textPrimary);
const TextStyle _smallStyle = TextStyle(
  color: AppColors.textSecondary,
  fontSize: 12,
);

String _stateLine(_AccountState? state) {
  if (state == null) return 'Checking…';
  if (!state.connected) return 'Not connected';
  final email = state.email;
  return email == null ? 'Connected' : 'Connected · $email';
}

// ------------------------------------------------------------
// LIST
// ------------------------------------------------------------

class ConnectedAccountsScreen extends StatefulWidget {
  const ConnectedAccountsScreen({super.key});

  @override
  State<ConnectedAccountsScreen> createState() =>
      _ConnectedAccountsScreenState();
}

class _ConnectedAccountsScreenState extends State<ConnectedAccountsScreen> {
  final Map<String, _AccountState> _states = <String, _AccountState>{};

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    for (final account in _accounts) {
      final state = await _readState(account);
      if (!mounted) return;
      setState(() => _states[account.provider] = state);
    }
  }

  Future<void> _open(_CloudAccount account) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _CloudAccountScreen(account: account),
      ),
    );
    if (!mounted) return;
    unawaited(_load());
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.background,
        title: const Text('Connected accounts'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(AppSpacing.lg),
        children: [
          const Text(
            'Clouds J-Cloud can save your laptop files to. Saves go from '
            'your laptop straight to the cloud.',
            style: _smallStyle,
          ),
          const SizedBox(height: AppSpacing.md),
          for (final account in _accounts)
            ListTile(
              leading: account.icon,
              title: Text(account.name, style: _titleStyle),
              subtitle: Text(
                _stateLine(_states[account.provider]),
                style: _smallStyle,
              ),
              trailing: const Icon(
                LucideIcons.chevronRight,
                color: AppColors.textSecondary,
              ),
              onTap: () => _open(account),
            ),
        ],
      ),
    );
  }
}

// ------------------------------------------------------------
// ONE CLOUD
// ------------------------------------------------------------

class _CloudAccountScreen extends StatefulWidget {
  const _CloudAccountScreen({required this.account});

  final _CloudAccount account;

  @override
  State<_CloudAccountScreen> createState() => _CloudAccountScreenState();
}

class _CloudAccountScreenState extends State<_CloudAccountScreen> {
  _AccountState? _state;
  String? _savesLine;
  bool _busy = false;

  _CloudAccount get _account => widget.account;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final state = await _readState(_account);
    if (!mounted) return;
    setState(() => _state = state);

    final saves = await _cloudSavesLine();
    if (!mounted) return;
    setState(() => _savesLine = saves);
  }

  /// Same checks, in the same order, as starting a save.
  Future<String> _cloudSavesLine() async {
    final plan = ApiService.subscriptionPlan.trim().toLowerCase();
    if (plan == 'basic' || plan == 'locked') return 'Premium plan only';

    final support = await ApiService.checkExportSupport();
    if (support == ExportSupport.supported) return 'Available';
    if (support == ExportSupport.noRemoteAccess) {
      return 'Needs remote access turned on in the laptop app';
    }
    if (support == ExportSupport.laptopNeedsUpdate) {
      return 'The laptop app needs updating';
    }
    return 'Can\'t reach your laptop right now';
  }

  void _say(String text, {bool error = false}) {
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    if (error) {
      AppSnackBar.error(messenger, text);
    } else {
      AppSnackBar.show(messenger, text);
    }
  }

  Future<void> _connect() async {
    setState(() => _busy = true);
    try {
      await _account.connect();
    } on CloudAccountException catch (e) {
      if (mounted && !e.cancelled) _say(e.message, error: true);
    } catch (_) {
      if (mounted) {
        _say('Could not connect ${_account.name}. Try again.', error: true);
      }
    }
    if (!mounted) return;
    setState(() => _busy = false);
    await _load();
  }

  Future<void> _disconnect() async {
    final name = _account.name;
    final manager = TransferManager.instance;

    // Saves started before the app was last closed count too.
    setState(() => _busy = true);
    await manager.restoreCloudSaves(force: true);
    final running = manager.activeCloudSaves(_account.provider).length;
    if (!mounted) return;
    setState(() => _busy = false);

    final lines = <String>[
      if (running == 1)
        'The save to $name that is in progress will be cancelled.',
      if (running > 1)
        'The $running saves to $name that are in progress will be '
            'cancelled.',
      'Files already saved in your $name stay there.',
      'You\'ll need to connect again to save to $name.',
    ];

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: Text(
          'Disconnect $name?',
          style: const TextStyle(color: AppColors.textPrimary),
        ),
        content: Text(
          lines.join('\n\n'),
          style: const TextStyle(color: AppColors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text(
              'Disconnect',
              style: TextStyle(color: AppColors.danger),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _busy = true);

    // 1. Stop this cloud's saves first, while the sign-in still exists.
    final notStopped = await manager.cancelCloudSaves(_account.provider);

    // 2. Remove access and forget the sign-in on this phone.
    var revoked = false;
    if (_account.isGoogle) {
      revoked = await GoogleDriveService.instance.disconnect();
    } else {
      await OneDriveService.instance.signOut();
    }
    await CloudSaveRecords.forgetProvider(_account.provider);

    if (!mounted) return;
    setState(() {
      _busy = false;
      _state = const _AccountState(connected: false);
    });

    final notes = <String>[
      '$name disconnected. Files already saved there stay in your $name.',
      if (_account.isGoogle && !revoked)
        'Google couldn\'t be reached to remove J-Cloud\'s access. You can '
            'remove it in your Google Account under Security → Your '
            'connections to third-party apps.',
      if (notStopped == 1)
        'One save didn\'t confirm it stopped. The laptop may still finish '
            'it.',
      if (notStopped > 1)
        '$notStopped saves didn\'t confirm they stopped. The laptop may '
            'still finish them.',
    ];
    _say(notes.join(' '), error: notes.length > 1);
  }

  Future<void> _openMicrosoftApps() async {
    try {
      final opened = await launchUrl(
        Uri.parse(_microsoftAppsPage),
        mode: LaunchMode.externalApplication,
      );
      if (!opened && mounted) {
        _say('Could not open the Microsoft page.', error: true);
      }
    } catch (_) {
      if (mounted) _say('Could not open the Microsoft page.', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    final connected = state?.connected ?? false;
    final name = _account.name;

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.background,
        title: Text(name),
      ),
      body: ListView(
        padding: const EdgeInsets.all(AppSpacing.lg),
        children: [
          if (_busy) const LinearProgressIndicator(),
          ListTile(
            leading: _account.icon,
            title: Text(
              state == null
                  ? 'Checking…'
                  : connected
                      ? (state.email == null
                          ? 'Connected'
                          : 'Connected as ${state.email}')
                      : 'Not connected',
              style: _titleStyle,
            ),
          ),
          ListTile(
            leading: const Icon(
              LucideIcons.cloudUpload,
              color: AppColors.accent,
            ),
            title: const Text('Cloud saves', style: _titleStyle),
            subtitle: Text(_savesLine ?? 'Checking…', style: _smallStyle),
          ),
          const SizedBox(height: AppSpacing.lg),
          if (state != null && connected)
            OutlinedButton(
              onPressed: _busy ? null : _disconnect,
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.danger,
                side: const BorderSide(color: AppColors.danger),
              ),
              child: Text('Disconnect $name'),
            ),
          if (state != null && !connected)
            ElevatedButton(
              onPressed: _busy ? null : _connect,
              child: Text('Connect $name'),
            ),
          const SizedBox(height: AppSpacing.lg),
          Text(
            'Disconnecting cancels saves to $name that are in progress and '
            'never deletes files already saved there.',
            style: _smallStyle,
          ),
          if (!_account.isGoogle) ...[
            const SizedBox(height: AppSpacing.md),
            const Text(
              'Microsoft doesn\'t let apps remove their own access. To remove '
              'J-Cloud\'s permission from a personal Microsoft account as '
              'well, open your Microsoft account\'s app permissions.',
              style: _smallStyle,
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _openMicrosoftApps,
                child: const Text(
                  'Open Microsoft app permissions',
                  style: TextStyle(color: AppColors.accent),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
