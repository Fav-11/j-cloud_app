// Phase 1 Android update card, shown in Settings.
//
// Auto-checks when Settings opens (and whenever the Settings tab becomes
// the visible tab), and offers a manual "Check for updates". The card
// never installs silently: "Install update" only opens Android's own
// installer for a file whose size and SHA-256 already matched the
// backend manifest.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../services/app_update_service.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';

class AppUpdateCard extends StatefulWidget {
  const AppUpdateCard({super.key, this.service, this.activeTab});

  /// Injected by tests. When null the card owns and disposes its service.
  final AppUpdateService? service;

  /// RootShell's current tab index; the card re-checks whenever the
  /// Settings tab becomes visible.
  final ValueListenable<int>? activeTab;

  static const int settingsTabIndex = 3;

  @override
  State<AppUpdateCard> createState() => _AppUpdateCardState();
}

class _AppUpdateCardState extends State<AppUpdateCard> {
  late final AppUpdateService _service;
  late final bool _ownsService;

  @override
  void initState() {
    super.initState();
    _service = widget.service ?? AppUpdateService();
    _ownsService = widget.service == null;
    _service.addListener(_onChanged);
    widget.activeTab?.addListener(_onTabChanged);
    unawaited(_bootstrap());
  }

  /// Asks the compiled flavor whether this build may self-update, then
  /// checks, so a channel that cannot install never offers a download.
  Future<void> _bootstrap() async {
    await _service.resolveSelfUpdateSupport();
    if (!mounted) return;
    unawaited(_service.check());
  }

  @override
  void didUpdateWidget(covariant AppUpdateCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeTab != widget.activeTab) {
      oldWidget.activeTab?.removeListener(_onTabChanged);
      widget.activeTab?.addListener(_onTabChanged);
    }
  }

  @override
  void dispose() {
    widget.activeTab?.removeListener(_onTabChanged);
    _service.removeListener(_onChanged);
    if (_ownsService) _service.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  void _onTabChanged() {
    if (widget.activeTab?.value == AppUpdateCard.settingsTabIndex) {
      unawaited(_service.check());
    }
  }

  @override
  Widget build(BuildContext context) {
    final service = _service;
    final installed = service.installedVersion;

    return Container(
      key: const Key('app_update_card'),
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                LucideIcons.refreshCw,
                color: AppColors.accent,
                size: 18,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  _title(service.phase),
                  style: const TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (installed != null)
                Text(
                  'v${installed.versionName} (${installed.versionCode})',
                  style: const TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          ..._body(service),
        ],
      ),
    );
  }

  String _title(AppUpdatePhase phase) {
    switch (phase) {
      case AppUpdatePhase.available:
      case AppUpdatePhase.downloading:
      case AppUpdatePhase.verifying:
      case AppUpdatePhase.readyToInstall:
      case AppUpdatePhase.installing:
        return 'Update available';
      case AppUpdatePhase.upToDate:
        return "You're on the latest version";
      case AppUpdatePhase.failed:
        return 'Update check failed';
      case AppUpdatePhase.checking:
      case AppUpdatePhase.idle:
        return 'App update';
    }
  }

  List<Widget> _body(AppUpdateService service) {
    final phase = service.phase;

    if (!service.updatesSupported) {
      return const [
        Text(
          'Updates for this build are managed by Google Play.',
          style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
        ),
      ];
    }

    switch (phase) {
      case AppUpdatePhase.idle:
      case AppUpdatePhase.checking:
        return const [
          Row(
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  color: AppColors.accent,
                  strokeWidth: 2,
                ),
              ),
              SizedBox(width: AppSpacing.sm),
              Text(
                'Checking for updates...',
                style: TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 13,
                ),
              ),
            ],
          ),
        ];

      case AppUpdatePhase.upToDate:
        return [
          const Text(
            "You're on the latest version.",
            style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
          ),
          const SizedBox(height: AppSpacing.sm),
          _secondaryButton('Check for updates', () => service.check()),
        ];

      case AppUpdatePhase.failed:
        return [
          if (service.errorMessage != null)
            Text(
              service.errorMessage!,
              style: const TextStyle(color: AppColors.danger, fontSize: 13),
            ),
          const SizedBox(height: AppSpacing.sm),
          _primaryButton('Try again', () => service.check()),
        ];

      case AppUpdatePhase.available:
        return _availableBody(service);

      case AppUpdatePhase.downloading:
        return _downloadingBody(service);

      case AppUpdatePhase.verifying:
        return const [
          Text(
            'Download complete · Verifying update...',
            style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
          ),
          SizedBox(height: AppSpacing.sm),
          LinearProgressIndicator(
            color: AppColors.accent,
            backgroundColor: AppColors.surfaceLight,
          ),
        ];

      case AppUpdatePhase.readyToInstall:
      case AppUpdatePhase.installing:
        return _readyBody(service);
    }
  }

  List<Widget> _availableBody(AppUpdateService service) {
    final info = service.availableUpdate;
    if (info == null) return const [];
    return [
      Text(
        'Version ${info.versionName}',
        style: const TextStyle(
          color: AppColors.textPrimary,
          fontSize: 14,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: AppSpacing.xs),
      const Text(
        'A new version of J-Cloud is available.',
        style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
      ),
      if (info.releaseNotes.trim().isNotEmpty) ...[
        const SizedBox(height: AppSpacing.sm),
        Text(
          info.releaseNotes.trim(),
          style: const TextStyle(color: AppColors.textSecondary, fontSize: 12),
        ),
      ],
      if (service.errorMessage != null) ...[
        const SizedBox(height: AppSpacing.sm),
        Text(
          service.errorMessage!,
          style: const TextStyle(color: AppColors.danger, fontSize: 13),
        ),
      ],
      const SizedBox(height: AppSpacing.md),
      Row(
        children: [
          _primaryButton(
            service.errorMessage != null ? 'Try again' : 'Update',
            () => service.download(),
          ),
          const SizedBox(width: AppSpacing.sm),
          _secondaryButton('Check for updates', () => service.check()),
        ],
      ),
    ];
  }

  List<Widget> _downloadingBody(AppUpdateService service) {
    final hasPercent = service.progress > 0;
    return [
      Text(
        hasPercent
            ? 'Downloading update... ${(service.progress * 100).round()}%'
            : 'Downloading update...',
        style: const TextStyle(color: AppColors.textSecondary, fontSize: 13),
      ),
      const SizedBox(height: AppSpacing.sm),
      LinearProgressIndicator(
        value: hasPercent ? service.progress : null,
        color: AppColors.accent,
        backgroundColor: AppColors.surfaceLight,
      ),
      const SizedBox(height: AppSpacing.sm),
      _secondaryButton('Cancel', service.cancelDownload),
    ];
  }

  List<Widget> _readyBody(AppUpdateService service) {
    final info = service.availableUpdate;
    final installing = service.phase == AppUpdatePhase.installing;
    return [
      if (info != null)
        Text(
          'Version ${info.versionName}',
          style: const TextStyle(
            color: AppColors.textPrimary,
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
      const SizedBox(height: AppSpacing.xs),
      const Text(
        'Update downloaded and verified.',
        style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
      ),
      if (service.needsInstallPermission) ...[
        const SizedBox(height: AppSpacing.sm),
        const Text(
          'Allow "Install unknown apps" for J-Cloud in Android settings, '
          'then tap Install update again.',
          style: TextStyle(color: AppColors.warning, fontSize: 13),
        ),
      ],
      if (service.errorMessage != null) ...[
        const SizedBox(height: AppSpacing.sm),
        Text(
          service.errorMessage!,
          style: const TextStyle(color: AppColors.danger, fontSize: 13),
        ),
      ],
      const SizedBox(height: AppSpacing.md),
      Row(
        children: [
          _primaryButton(
            installing ? 'Opening installer...' : 'Install update',
            installing ? null : () => service.install(),
          ),
          if (!installing) ...[
            const SizedBox(width: AppSpacing.sm),
            _secondaryButton('Check for updates', () => service.check()),
          ],
        ],
      ),
    ];
  }

  Widget _primaryButton(String label, VoidCallback? onPressed) {
    return ElevatedButton(
      key: const Key('app_update_primary'),
      style: ElevatedButton.styleFrom(
        backgroundColor: AppColors.accent,
        foregroundColor: AppColors.onAccent,
        disabledBackgroundColor: AppColors.surfaceLight,
        disabledForegroundColor: AppColors.textSecondary,
        elevation: 0,
        minimumSize: const Size(0, 48),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.sm,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
      ),
      onPressed: onPressed,
      child: Text(
        label,
        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      ),
    );
  }

  Widget _secondaryButton(String label, VoidCallback? onPressed) {
    return TextButton(
      key: const Key('app_update_secondary'),
      style: TextButton.styleFrom(
        foregroundColor: AppColors.accent,
        minimumSize: const Size(0, 48),
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      ),
      onPressed: onPressed,
      child: Text(
        label,
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
      ),
    );
  }
}
