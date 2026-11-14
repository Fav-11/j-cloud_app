import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../models/api_result.dart';
import '../services/api_service.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../widgets/app_snack_bar.dart';
import '../widgets/delayed_spinner.dart';

class AllowedFoldersScreen extends StatefulWidget {
  const AllowedFoldersScreen({super.key});

  @override
  State<AllowedFoldersScreen> createState() => _AllowedFoldersScreenState();
}

class _AllowedFoldersScreenState extends State<AllowedFoldersScreen> {
  late Future<ApiResult<List<Map<String, dynamic>>>> _foldersFuture;

  @override
  void initState() {
    super.initState();
    _loadFolders();
  }

  void _loadFolders() {
    setState(() {
      _foldersFuture = ApiService.fetchAllowedFoldersResult();
    });
  }

  void _showAddFolderDialog() async {
    final aliasController = TextEditingController();
    final pathController = TextEditingController();

    // Fetch the Windows home directory from the laptop server so the
    // path field starts from a real, dynamically-obtained base.
    String homeDir = r'C:\Users\'; // fallback hint
    try {
      final status = await ApiService.getSystemStatus();
      if (status != null && status['home_directory'] != null) {
        homeDir = status['home_directory'].toString();
        if (!homeDir.endsWith('\\')) homeDir += '\\';
      }
    } catch (_) {
      // Keep the fallback hint if the server is unreachable.
    }

    pathController.text = homeDir;

    // Captured before the dialog opens, so it is never read off a
    // context that has been disposed across the await below (D40).
    final messenger = ScaffoldMessenger.of(context);

    showDialog(
      context: context,
      builder: (dialogContext) {
        return PopScope(
          canPop: true,
          onPopInvokedWithResult: (didPop, result) {
            if (didPop) {
              aliasController.dispose();
              pathController.dispose();
            }
          },
          child: AlertDialog(
          backgroundColor: AppColors.surface,
          title: const Text(
            'Add Allowed Folder',
            style: TextStyle(
              color: AppColors.textPrimary,
            ),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: aliasController,
                style: const TextStyle(
                  color: AppColors.textPrimary,
                ),
                decoration: const InputDecoration(
                  labelText: 'Folder name',
                  hintText: 'e.g. Pictures',
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              TextField(
                controller: pathController,
                style: const TextStyle(
                  color: AppColors.textPrimary,
                ),
                decoration: InputDecoration(
                  labelText: 'Laptop folder path',
                  hintText: homeDir.isEmpty
                      ? r'C:\Users\FAV-11\Pictures'
                      : '${homeDir}Documents',
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(dialogContext);
              },
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.accent,
                foregroundColor: AppColors.onAccent,
              ),
              onPressed: () async {
                final alias = aliasController.text.trim();
                final path = pathController.text.trim();

                if (alias.isEmpty || path.isEmpty) {
                  return;
                }

                Navigator.pop(dialogContext);

                final success = await ApiService.allowFolder(
                  folderAlias: alias,
                  absolutePath: path,
                );

                if (!mounted) return;

                if (success) {
                  _loadFolders();

                  AppSnackBar.success(
                    messenger,
                    'Folder added successfully',
                  );
                } else {
                  AppSnackBar.error(
                    messenger,
                    'Could not add folder. Check the path.',
                  );
                }
              },
              child: const Text('Add'),
            ),
          ],
        ),
      );
      },
    );
  }

  /// Shown when the laptop refused or could not be reached.
  ///
  /// Previously any failure produced "No allowed folders yet", which
  /// told the user their configuration was empty when in fact the app
  /// had no idea. An unreachable laptop and an empty allow-list are
  /// very different problems with very different fixes.
  Widget _buildFailure(ApiFailure failure) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xxl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              failure.isAuthProblem
                  ? LucideIcons.lock
                  : LucideIcons.cloudOff,
              color: AppColors.textTertiary,
              size: 40,
            ),
            const SizedBox(height: AppSpacing.md),
            Text(
              failure.message,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: AppSpacing.lg),
            OutlinedButton(
              onPressed: _loadFolders,
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.accent,
                side: const BorderSide(color: AppColors.accent),
              ),
              child: const Text('Try again'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmRemove(Map<String, dynamic> folder) async {
    final rawId = folder['id'];

    if (rawId == null) return;

    // tryParse, not parse. A non-numeric id from the server used to
    // throw a FormatException straight out of the button callback,
    // which surfaced as an unhandled error rather than a message (D29).
    final folderId = int.tryParse(rawId.toString());

    // Captured before the two awaits below (D40, analyzer 272:30/280:30).
    final messenger = ScaffoldMessenger.of(context);

    if (folderId == null) {
      AppSnackBar.error(
        messenger,
        'This folder entry is malformed and cannot be removed.',
      );
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: AppColors.surface,
          title: const Text(
            'Remove folder?',
            style: TextStyle(color: AppColors.textPrimary),
          ),
          content: Text(
            'Remove "${folder['alias']}" from My Cloud access?',
            style: const TextStyle(color: AppColors.textSecondary),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(dialogContext, false);
              },
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.danger,
                foregroundColor: Colors.white,
              ),
              onPressed: () {
                Navigator.pop(dialogContext, true);
              },
              child: const Text('Remove'),
            ),
          ],
        );
      },
    );

    if (confirmed != true) return;

    final success = await ApiService.removeAllowedFolder(folderId);

    if (!mounted) return;

    if (success) {
      _loadFolders();

      AppSnackBar.success(messenger, 'Folder removed successfully');
    } else {
      AppSnackBar.error(messenger, 'Could not remove folder.');
    }
  }

  Widget _buildFolderTile(Map<String, dynamic> folder) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: const Icon(
        LucideIcons.folderKey,
        color: AppColors.accent,
      ),
      title: Text(
        folder['alias']?.toString() ?? 'Folder',
        style: const TextStyle(
          color: AppColors.textPrimary,
          fontWeight: FontWeight.w600,
        ),
      ),
      subtitle: Text(
        folder['path']?.toString() ?? '',
        style: const TextStyle(
          color: AppColors.textSecondary,
          fontSize: 11,
        ),
      ),
      trailing: IconButton(
        icon: const Icon(
          LucideIcons.trash2,
          color: AppColors.danger,
        ),
        onPressed: () => _confirmRemove(folder),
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
        title: const Text('Allowed Folders'),
      ),
      floatingActionButton: FloatingActionButton(
        backgroundColor: AppColors.accent,
        foregroundColor: AppColors.onAccent,
        onPressed: _showAddFolderDialog,
        child: const Icon(LucideIcons.plus),
      ),
      body: FutureBuilder<ApiResult<List<Map<String, dynamic>>>>(
        future: _foldersFuture,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            // No-flash contract: quick loads show nothing, slow loads
            // fade the spinner in.
            return const Center(child: DelayedSpinner());
          }

          final result = snapshot.data;

          if (result == null || result.isFailure) {
            return _buildFailure(
              result?.failure ??
                  const ApiFailure(
                    kind: FailureKind.unknown,
                    message: 'Could not load your allowed folders.',
                  ),
            );
          }

          final folders = result.data ?? <Map<String, dynamic>>[];

          if (folders.isEmpty) {
            return const Center(
              child: Padding(
                padding: EdgeInsets.all(AppSpacing.xxl),
                child: Text(
                  'No allowed folders yet.\nUse + to share a folder from your laptop.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
            );
          }

          return RefreshIndicator(
            onRefresh: () async {
              _loadFolders();
            },
            color: AppColors.accent,
            child: CustomScrollView(
              slivers: [
                SliverList(
                  delegate: SliverChildListDelegate(
                    folders
                        .map(
                          (folder) => _buildFolderTile(folder),
                        )
                        .toList(),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
