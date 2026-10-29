import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/api_result.dart';
import '../services/api_service.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../widgets/app_snack_bar.dart';
import '../widgets/upgrade_dialog.dart';
import 'file_browser_screen.dart';

/// Files-tab landing page. Lists only the laptop's allowed folders;
/// tapping one browses its exact server-reported path.
class AllowedFolderBrowser extends StatefulWidget {
  const AllowedFolderBrowser({super.key});

  @override
  State<AllowedFolderBrowser> createState() => AllowedFolderBrowserState();
}

class AllowedFolderBrowserState extends State<AllowedFolderBrowser> {
  bool _loading = false;
  List<Map<String, dynamic>> _folders = <Map<String, dynamic>>[];
  ApiFailure? _failure;

  @override
  void initState() {
    super.initState();
    refresh();
  }

  /// Called when the Files tab is selected, and on pull-to-refresh.
  Future<void> refresh() async {
    if (_loading) return;
    setState(() => _loading = true);
    final result = await ApiService.fetchAllowedFoldersResult();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _failure = result.failure;
      _folders = result.data ?? <Map<String, dynamic>>[];
    });
  }

  String _name(Map<String, dynamic> folder) {
    final alias = folder['alias']?.toString().trim() ?? '';
    if (alias.isNotEmpty) return alias;
    final path = folder['path']?.toString() ?? '';
    final parts = path.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty);
    return parts.isEmpty ? 'Folder' : parts.last;
  }

  Future<void> _open(Map<String, dynamic> folder) async {
    final path = folder['path']?.toString() ?? '';
    if (path.trim().isEmpty) {
      AppSnackBar.error(
        ScaffoldMessenger.of(context),
        'The laptop did not report this folder path.',
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => FileBrowserScreen(
          directoryPath: path,
          displayName: _name(folder),
        ),
      ),
    );
    if (mounted) await refresh();
  }

  Widget _failurePanel(ApiFailure failure) {
    final status = failure.statusCode;
    final planLimit = status != null &&
        ApiService.isPlanLimitResponse(status, failure.message);
    return Column(
      children: [
        const SizedBox(height: AppSpacing.xxl),
        Icon(
          failure.isAuthProblem ? LucideIcons.lock : LucideIcons.cloudOff,
          color: AppColors.accent,
          size: 40,
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          failure.message,
          textAlign: TextAlign.center,
          style: const TextStyle(color: AppColors.textSecondary),
        ),
        const SizedBox(height: AppSpacing.md),
        if (planLimit)
          TextButton(
            onPressed: () async {
              await UpgradeDialog.showIfPlanLimit(
                context,
                statusCode: status,
                message: failure.message,
              );
            },
            child: const Text('See plans',
                style: TextStyle(color: AppColors.accent)),
          )
        else
          TextButton(
            onPressed: refresh,
            child: const Text('Try again',
                style: TextStyle(color: AppColors.accent)),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        // RootShell already applies the system safe-area padding.
        primary: false,
        automaticallyImplyLeading: false,
        backgroundColor: AppColors.background,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text(
          'Files',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: AppColors.textPrimary,
            fontSize: 20,
            fontWeight: FontWeight.w600,
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'Refresh allowed folders',
            onPressed: _loading ? null : refresh,
            icon: const Icon(LucideIcons.refreshCw, color: AppColors.accent),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator(color: AppColors.accent))
          : RefreshIndicator(
              onRefresh: refresh,
              color: AppColors.accent,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(AppSpacing.xl),
                children: [
                  const Text(
                    'Choose an allowed folder to view its files.',
                    style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
                  ),
                  const SizedBox(height: AppSpacing.lg),
                  if (_failure != null)
                    _failurePanel(_failure!)
                  else if (_folders.isEmpty)
                    const Padding(
                      padding: EdgeInsets.only(top: AppSpacing.xxl),
                      child: Column(
                        children: [
                          Icon(LucideIcons.folderKey, color: AppColors.accent, size: 40),
                          SizedBox(height: AppSpacing.md),
                          Text(
                            'No allowed folders yet. Add one in Settings > Allowed folders.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: AppColors.textSecondary),
                          ),
                        ],
                      ),
                    )
                  else
                    for (final folder in _folders)
                      Container(
                        margin: const EdgeInsets.only(bottom: AppSpacing.sm),
                        decoration: BoxDecoration(
                          color: AppColors.surface,
                          borderRadius: BorderRadius.circular(AppRadius.md),
                          border: Border.all(color: AppColors.divider),
                        ),
                        child: ListTile(
                          leading: const Icon(LucideIcons.folder, color: AppColors.accent),
                          title: Text(
                            _name(folder),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: AppColors.textPrimary),
                          ),
                          subtitle: Text(
                            folder['path']?.toString() ?? '',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: AppColors.textSecondary, fontSize: 11),
                          ),
                          trailing: const Icon(LucideIcons.chevronRight,
                              color: AppColors.accent),
                          onTap: () => _open(folder),
                        ),
                      ),
                ],
              ),
            ),
    );
  }
}
