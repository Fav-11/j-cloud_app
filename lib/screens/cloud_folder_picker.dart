// F10 Phase 1b: pick the OneDrive folder a file is saved into.
// F10 Phase 2: works for any CloudFolderSource (OneDrive, Google Drive).
//
// Put this file in the SAME folder as file_details_sheet.dart.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../services/cloud/cloud_source.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../widgets/app_snack_bar.dart';
import '../widgets/delayed_spinner.dart';

/// The folder the user chose.
class CloudFolderChoice {
  const CloudFolderChoice({required this.folderId, required this.label});

  /// Null means the top level the picker started in (OneDrive "My
  /// files", or the "J-Cloud" folder in Google Drive).
  final String? folderId;

  /// Readable path, e.g. "My files › Documents".
  final String label;
}

class CloudFolderPicker extends StatefulWidget {
  const CloudFolderPicker({
    super.key,
    required this.fileName,
    required this.source,
  });

  final String fileName;

  /// The cloud being browsed.
  final CloudFolderSource source;

  @override
  State<CloudFolderPicker> createState() => _CloudFolderPickerState();
}

class _CloudFolderPickerState extends State<CloudFolderPicker> {
  final List<CloudFolder> _trail = <CloudFolder>[];
  final TextEditingController _nameController = TextEditingController();

  List<CloudFolder> _folders = <CloudFolder>[];
  bool _loading = true;
  bool _needsSignIn = false;
  String? _error;

  /// Ignores a slow answer for a folder the user has already left.
  int _request = 0;

  String? get _currentId => _trail.isEmpty ? null : _trail.last.id;

  CloudFolderSource get _source => widget.source;

  String get _label => _trail.isEmpty
      ? _source.rootLabel
      : '${_source.rootLabel} › ${_trail.map((f) => f.name).join(' › ')}';

  @override
  void initState() {
    super.initState();
    _fetch();
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _fetch() async {
    final request = ++_request;
    try {
      final folders = await _source.listFolders(_currentId);
      if (!mounted || request != _request) return;
      setState(() {
        _folders = folders;
        _loading = false;
        _error = null;
        _needsSignIn = false;
      });
    } on CloudAccountException catch (e) {
      if (!mounted || request != _request) return;
      setState(() {
        _folders = <CloudFolder>[];
        _loading = false;
        _error = e.message;
        _needsSignIn = e.needsSignIn;
      });
    }
  }

  void _reload() {
    setState(() {
      _loading = true;
      _error = null;
    });
    _fetch();
  }

  Future<void> _retry() async {
    if (_needsSignIn) {
      try {
        await _source.ensureSignedIn();
      } on CloudAccountException catch (e) {
        if (!mounted) return;
        if (!e.cancelled) setState(() => _error = e.message);
        return;
      }
      if (!mounted) return;
    }
    _reload();
  }

  void _openFolder(CloudFolder folder) {
    _trail.add(folder);
    _reload();
  }

  void _goUp() {
    if (_trail.isEmpty) return;
    _trail.removeLast();
    _reload();
  }

  void _saveHere() {
    Navigator.of(context).pop(
      CloudFolderChoice(folderId: _currentId, label: _label),
    );
  }

  Future<void> _newFolder() async {
    _nameController.clear();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text(
          'New folder',
          style: TextStyle(color: AppColors.textPrimary),
        ),
        content: TextField(
          controller: _nameController,
          autofocus: true,
          style: const TextStyle(color: AppColors.textPrimary),
          decoration: const InputDecoration(hintText: 'Folder name'),
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, _nameController.text),
            child: const Text('Create'),
          ),
        ],
      ),
    );

    if (name == null || name.trim().isEmpty || !mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    try {
      final created = await _source.createFolder(_currentId, name);
      if (!mounted) return;
      _openFolder(created);
    } on CloudAccountException catch (e) {
      AppSnackBar.error(messenger, e.message);
    }
  }

  Future<void> _signOut() async {
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    await _source.signOut();
    AppSnackBar.show(messenger, 'Signed out of ${_source.displayName}.');
    navigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    // System back goes up one folder; at the top it closes the picker.
    return PopScope<Object?>(
      canPop: _trail.isEmpty,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _goUp();
      },
      child: Scaffold(
        backgroundColor: AppColors.background,
        appBar: AppBar(
          backgroundColor: AppColors.background,
          elevation: 0,
          leading: IconButton(
            icon: Icon(
              _trail.isEmpty ? LucideIcons.x : LucideIcons.arrowLeft,
            ),
            tooltip: _trail.isEmpty ? 'Cancel' : 'Up one folder',
            onPressed:
                _trail.isEmpty ? () => Navigator.of(context).pop() : _goUp,
          ),
          title: Text(
            _trail.isEmpty ? _source.displayName : _trail.last.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          actions: [
            IconButton(
              icon: const Icon(LucideIcons.folderPlus),
              tooltip: 'New folder',
              onPressed: _loading || _error != null ? null : _newFolder,
            ),
            PopupMenuButton<String>(
              onSelected: (value) {
                if (value == 'signout') _signOut();
              },
              itemBuilder: (_) => [
                PopupMenuItem<String>(
                  value: 'signout',
                  child: Text('Sign out of ${_source.displayName}'),
                ),
              ],
            ),
          ],
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xl,
                AppSpacing.sm,
                AppSpacing.xl,
                AppSpacing.sm,
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'Saving "${widget.fileName}" to: $_label',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AppColors.textTertiary,
                    fontSize: 12,
                  ),
                ),
              ),
            ),
            const Divider(height: 1, color: AppColors.divider),
            Expanded(child: _body()),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.md),
                child: SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.accent,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                        vertical: AppSpacing.md,
                      ),
                    ),
                    onPressed: _loading || _error != null ? null : _saveHere,
                    icon: const Icon(LucideIcons.cloudUpload),
                    label: const Text('Save here'),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    if (_loading) {
      // No-flash contract: quick loads show nothing, slow loads fade
      // the spinner in.
      return const Center(child: DelayedSpinner());
    }

    final error = _error;
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                LucideIcons.cloudOff,
                size: 40,
                color: AppColors.textTertiary,
              ),
              const SizedBox(height: AppSpacing.md),
              Text(
                error,
                textAlign: TextAlign.center,
                style: const TextStyle(color: AppColors.textSecondary),
              ),
              const SizedBox(height: AppSpacing.md),
              TextButton(
                onPressed: _retry,
                child: Text(
                  _needsSignIn ? 'Sign in again' : 'Try again',
                  style: const TextStyle(color: AppColors.accent),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (_folders.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(AppSpacing.xl),
          child: Text(
            'No folders here. You can save here, or create a new folder.',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textTertiary),
          ),
        ),
      );
    }

    return ListView.separated(
      itemCount: _folders.length,
      separatorBuilder: (_, __) =>
          const Divider(height: 1, color: AppColors.divider),
      itemBuilder: (context, index) {
        final folder = _folders[index];
        return ListTile(
          leading: const Icon(LucideIcons.folder, color: AppColors.accent),
          title: Text(
            folder.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: AppColors.textPrimary),
          ),
          trailing: const Icon(
            LucideIcons.chevronRight,
            color: AppColors.textTertiary,
          ),
          onTap: () => _openFolder(folder),
        );
      },
    );
  }
}
