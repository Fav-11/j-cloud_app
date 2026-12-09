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

  /// Opens the Add Allowed Folder dialog.
  ///
  /// The dialog owns its text controllers and disposes them from its own
  /// [State.dispose]. This screen supplies the initial path and performs
  /// the request once the dialog has returned the user's input.
  Future<void> _showAddFolderDialog() async {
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

    // The await above can outlive this screen.
    if (!mounted) return;

    // Captured before the dialog opens, so it is never read off a
    // context that has been disposed across the await below (D40).
    final messenger = ScaffoldMessenger.of(context);

    final request = await showDialog<_AddFolderRequest>(
      context: context,
      builder: (dialogContext) => _AddFolderDialog(initialPath: homeDir),
    );

    // Cancelled: Cancel button, back gesture, or a barrier tap.
    if (request == null || !mounted) return;

    final success = await ApiService.allowFolder(
      folderAlias: request.alias,
      absolutePath: request.path,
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
              failure.isAuthProblem ? LucideIcons.lock : LucideIcons.cloudOff,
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
      contentPadding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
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

/// What the Add Allowed Folder dialog returns once the user confirms.
class _AddFolderRequest {
  const _AddFolderRequest({required this.alias, required this.path});

  final String alias;
  final String path;
}

/// The Add Allowed Folder dialog.
///
/// It owns its [TextEditingController]s and disposes them in [dispose],
/// which runs when the route is unmounted: after the closing animation,
/// and after the TextFields that listen to those controllers are gone.
///
/// This used to be a `PopScope` in a builder, disposing both controllers
/// from `onPopInvokedWithResult`. That callback fires as soon as the route
/// is popped, while the dialog is still mounted and still rebuilding for
/// its exit transition, so the fields were rebuilt against a disposed
/// controller ("A TextEditingController was used after being disposed",
/// thrown from `_AnimatedState.didUpdateWidget`). The failure hit while
/// the route's subtree was mid-update, leaving an
/// `AnimatedDefaultTextStyle` both dirty and detached, which surfaced as
/// the framework.dart:6281 `_dependents.isEmpty` assertion in
/// `InheritedElement.debugDeactivated` right after tapping Add.
class _AddFolderDialog extends StatefulWidget {
  const _AddFolderDialog({required this.initialPath});

  /// Pre-filled value for the path field, including a trailing separator.
  final String initialPath;

  @override
  State<_AddFolderDialog> createState() => _AddFolderDialogState();
}

class _AddFolderDialogState extends State<_AddFolderDialog> {
  late final TextEditingController _aliasController;
  late final TextEditingController _pathController;

  /// Set once a request has been returned, so a double tap on Add cannot
  /// pop the route twice.
  bool _submitted = false;

  @override
  void initState() {
    super.initState();
    _aliasController = TextEditingController();
    _pathController = TextEditingController(text: widget.initialPath);
  }

  @override
  void dispose() {
    _aliasController.dispose();
    _pathController.dispose();
    super.dispose();
  }

  void _submit() {
    if (_submitted) return;

    final alias = _aliasController.text.trim();
    final path = _pathController.text.trim();

    if (alias.isEmpty || path.isEmpty) {
      return;
    }

    _submitted = true;

    Navigator.pop(
      context,
      _AddFolderRequest(alias: alias, path: path),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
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
            controller: _aliasController,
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
            controller: _pathController,
            style: const TextStyle(
              color: AppColors.textPrimary,
            ),
            decoration: InputDecoration(
              labelText: 'Laptop folder path',
              hintText: widget.initialPath.isEmpty
                  ? r'C:\Users\username\Pictures'
                  : '${widget.initialPath}Documents',
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () {
            Navigator.pop(context);
          },
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.accent,
            foregroundColor: AppColors.onAccent,
          ),
          onPressed: _submit,
          child: const Text('Add'),
        ),
      ],
    );
  }
}
