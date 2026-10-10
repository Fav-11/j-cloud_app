// lib/screens/file_browser_screen.dart

import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import '../models/app_file.dart';
import '../models/api_result.dart';
import '../services/api_service.dart';
import '../services/transfer_manager.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../widgets/file_list_item.dart';
import '../widgets/upgrade_dialog.dart';
import 'file_details_sheet.dart';

class FileBrowserScreen extends StatefulWidget {
  final bool embedded;
  final String? directoryPath;
  final String displayName;

  const FileBrowserScreen({
    super.key,
    this.embedded = false,
    this.directoryPath,
    this.displayName = 'Files',
  });

  @override
  State<FileBrowserScreen> createState() => _FileBrowserScreenState();
}

/// How the file list is ordered (client-side).
enum _FileSort { name, modified, size }

class _FileBrowserScreenState extends State<FileBrowserScreen> {
  // Uploads AND downloads both run through the TransferManager queue,
  // so every transfer appears in the Transfers screen with live
  // progress and a cancel action. The FAB below reflects whether any
  // transfer is active by observing the manager, not local flags.

  // Upload progress is owned by TransferManager; this screen keeps no
  // local upload flags. The FAB observes the manager instead.

  // ------------------------------------------------------------
  // LIST CONTROLS (client-side only)
  // ------------------------------------------------------------
  // Sort, search and the grid/list toggle all operate on the list
  // the server already returned, so no backend change is involved.

  final TextEditingController _searchController = TextEditingController();

  String _searchQuery = '';
  _FileSort _sort = _FileSort.name;
  bool _sortAscending = true;
  bool _gridView = false;

  // ------------------------------------------------------------
  // PAGINATION
  // ------------------------------------------------------------
  // The laptop returns one page at a time plus a total, so we can
  // append pages and know when to stop. Page size is fixed here;
  // the laptop refuses pages larger than 500 (F3 / D02).

  static const int _pageSize = 50;

  // Entries already held locally (accumulated across page loads).
  List<AppFile> _loaded = <AppFile>[];
  int _total = 0;
  int _nextOffset = 0;
  bool _loadingMore = false;
  bool _initialLoaded = false;

  /// Why the last load failed, or null if it succeeded.
  ///
  /// The old `String? _loadError` was assigned to itself and never
  /// read, so a refused or unreachable directory rendered exactly like
  /// an empty one.
  ApiFailure? _loadFailure;

  /// Whether the laptop returned real paging metadata. See PagedFiles.
  bool _serverPaginated = false;

  @override
  void initState() {
    super.initState();
    _loadFirstPage();
  }

  /// Reload from page one. Kept as the single refresh entry point
  /// used by callers (pull-to-refresh, after upload/rename/delete).
  void _loadFiles() {
    _loadFirstPage();
  }

  // ------------------------------------------------------------
  // PAGED LOADING
  // ------------------------------------------------------------

  Future<void> _loadFirstPage() async {
    setState(() {
      _initialLoaded = false;
      _loadFailure = null;
    });

    final result = await ApiService.fetchFilesPagedResult(
      directoryPath: widget.directoryPath,
      limit: _pageSize,
      offset: 0,
    );

    if (!mounted) return;

    setState(() {
      _initialLoaded = true;

      if (result.isFailure) {
        _loadFailure = result.failure;
        _loaded = <AppFile>[];
        _total = 0;
        _nextOffset = 0;
        _serverPaginated = false;
        return;
      }

      final page = result.data!;

      _loadFailure = null;
      _loaded = page.items;
      _total = page.total;
      _nextOffset = page.items.length;
      _serverPaginated = page.serverPaginated;
    });

    // A search or sort still in place after a reload needs every page.
    if (!result.isFailure && _needsAllPages) {
      _loadAllRemaining();
    }
  }

  Future<void> _loadMore() async {
    if (_loadingMore) return;
    if (!_serverPaginated) return;
    if (_nextOffset >= _total) return;

    setState(() => _loadingMore = true);

    final result = await ApiService.fetchFilesPagedResult(
      directoryPath: widget.directoryPath,
      limit: _pageSize,
      offset: _nextOffset,
    );

    if (!mounted) return;

    setState(() {
      _loadingMore = false;

      if (result.isFailure) {
        // Keep what is already on screen; report the new failure.
        _loadFailure = result.failure;
        return;
      }

      final page = result.data!;

      _loaded = <AppFile>[..._loaded, ...page.items];
      _total = page.total;
      _nextOffset += page.items.length;
      _serverPaginated = page.serverPaginated;
    });
  }

  // ------------------------------------------------------------
  // SEARCH AND SORT OVER A PAGED FOLDER (F3 / D02)
  // ------------------------------------------------------------
  // Search and sort run on the phone, over what is loaded. With
  // paging, a search or any sort other than name A-Z would only see
  // the first pages, so the rest are loaded first, up to a cap.
  // Name A-Z is the laptop's own order, so it needs no extra loads.

  static const int _maxAutoLoad = 2000;

  bool _loadingAll = false;

  bool get _needsAllPages =>
      _searchQuery.trim().isNotEmpty ||
      _sort != _FileSort.name ||
      !_sortAscending;

  Future<void> _loadAllRemaining() async {
    if (_loadingAll) return;

    _loadingAll = true;

    try {
      while (mounted &&
          _serverPaginated &&
          _nextOffset < _total &&
          _loaded.length < _maxAutoLoad) {
        final before = _nextOffset;

        await _loadMore();

        // No progress: a failure (shown as usual) or a manual Load
        // more already running. Stop; the next change tries again.
        if (_nextOffset == before) break;
      }
    } finally {
      _loadingAll = false;
    }
  }

  void _afterControlsChanged() {
    if (_needsAllPages) {
      _loadAllRemaining();
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  /// Apply search + sort to the server-provided list.
  List<AppFile> _applyControls(List<AppFile> items) {
    var result = List<AppFile>.from(items);

    final query = _searchQuery.trim().toLowerCase();

    if (query.isNotEmpty) {
      result =
          result.where((f) => f.name.toLowerCase().contains(query)).toList();
    }

    int compare(AppFile a, AppFile b) {
      switch (_sort) {
        case _FileSort.modified:
          return a.modified.compareTo(b.modified);
        case _FileSort.size:
          return a.size.compareTo(b.size);
        case _FileSort.name:
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      }
    }

    // Folders always sort ahead of files, then by the chosen key.
    result.sort((a, b) {
      if (a.isFolder != b.isFolder) {
        return a.isFolder ? -1 : 1;
      }

      final c = compare(a, b);
      return _sortAscending ? c : -c;
    });

    return result;
  }

  Future<void> _pickAndUpload({
    required bool mediaOnly,
  }) async {
    final files = await FilePicker.pickFiles(
      type: mediaOnly ? FileType.media : FileType.any,
    );

    if (kDebugMode) {
      print('UPLOAD: picker returned ${files.length} file(s)');
    }
    if (files.isEmpty || files.single.path == null) return;

    final file = File(files.single.path!);

    // Queue the upload instead of running it inline. It now appears
    // in the Transfers screen with live progress and can be cancelled,
    // exactly like downloads.
    TransferManager.instance.enqueueUpload(
      file: file,
      destinationDirectory: widget.directoryPath,
    );

    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content:
            Text('Uploading ${file.path.split(Platform.pathSeparator).last}…'),
      ),
    );

    // The list is refreshed when the user returns to it; the upload
    // itself runs in the background queue.
    _loadFiles();
  }

  void _showUploadSheet(BuildContext context) {
    showModalBottomSheet(
      context: context,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(AppRadius.xl),
        ),
      ),
      builder: (context) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.xl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Add',
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: AppSpacing.lg),
                ListTile(
                  leading: const Icon(
                    Icons.image_outlined,
                    color: AppColors.accent,
                  ),
                  title: const Text(
                    'Photos & Videos',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                    ),
                  ),
                  onTap: () {
                    Navigator.pop(context);
                    _pickAndUpload(mediaOnly: true);
                  },
                ),
                ListTile(
                  leading: const Icon(
                    Icons.insert_drive_file_outlined,
                    color: AppColors.accent,
                  ),
                  title: const Text(
                    'Document or Archive',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                    ),
                  ),
                  onTap: () {
                    Navigator.pop(context);
                    _pickAndUpload(mediaOnly: false);
                  },
                ),
                ListTile(
                  leading: const Icon(
                    Icons.create_new_folder_outlined,
                    color: AppColors.accent,
                  ),
                  title: const Text(
                    'Create folder',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                    ),
                  ),
                  onTap: () {
                    Navigator.pop(context);
                    _showCreateFolderDialog(context);
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _showCreateFolderDialog(BuildContext context) {
    final controller = TextEditingController();

    showDialog(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: AppColors.surface,
          title: const Text(
            'New folder',
            style: TextStyle(
              color: AppColors.textPrimary,
            ),
          ),
          content: TextField(
            controller: controller,
            autofocus: true,
            style: const TextStyle(
              color: AppColors.textPrimary,
            ),
            decoration: const InputDecoration(
              hintText: 'Folder name',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(dialogContext);
              },
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () async {
                final name = controller.text.trim();

                if (name.isEmpty) return;

                Navigator.pop(dialogContext);

                // Typed variant: surfaces the real reason on failure
                // (e.g. a reserved-name or permission message) instead
                // of a generic one.
                final result = await ApiService.createFolderTyped(
                  widget.directoryPath,
                  name,
                );

                if (result.success) {
                  _loadFiles();
                } else if (context.mounted) {
                  // F4: a plan limit opens the upgrade prompt.
                  final handled = await UpgradeDialog.showIfPlanLimit(
                    context,
                    statusCode: result.statusCode,
                    message: result.message,
                  );

                  if (!handled && context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(result.message),
                        backgroundColor: AppColors.danger,
                      ),
                    );
                  }
                }
              },
              child: const Text('Create'),
            ),
          ],
        );
      },
    );
  }

  // ------------------------------------------------------------
  // CONTROLS BAR (search + sort + view toggle)
  // ------------------------------------------------------------

  Widget _buildControlsBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        0,
        AppSpacing.xl,
        AppSpacing.sm,
      ),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchController,
                  onChanged: (v) {
                    setState(() => _searchQuery = v);
                    _afterControlsChanged();
                  },
                  style: const TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 14,
                  ),
                  decoration: InputDecoration(
                    hintText: 'Search files',
                    prefixIcon: const Icon(
                      Icons.search_rounded,
                      color: AppColors.textTertiary,
                      size: 20,
                    ),
                    suffixIcon: _searchQuery.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(
                              Icons.close_rounded,
                              color: AppColors.textTertiary,
                              size: 18,
                            ),
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _searchQuery = '');
                            },
                          ),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      vertical: 10,
                      horizontal: 12,
                    ),
                  ),
                ),
              ),

              const SizedBox(width: 8),

              // Sort menu
              PopupMenuButton<_FileSort>(
                color: AppColors.surface,
                icon: const Icon(
                  Icons.sort_rounded,
                  color: AppColors.textSecondary,
                ),
                onSelected: (value) {
                  setState(() {
                    if (_sort == value) {
                      _sortAscending = !_sortAscending;
                    } else {
                      _sort = value;
                      _sortAscending = true;
                    }
                  });
                  _afterControlsChanged();
                },
                itemBuilder: (context) => const [
                  PopupMenuItem(
                    value: _FileSort.name,
                    child: Text(
                      'Name',
                      style: TextStyle(color: AppColors.textPrimary),
                    ),
                  ),
                  PopupMenuItem(
                    value: _FileSort.modified,
                    child: Text(
                      'Date modified',
                      style: TextStyle(color: AppColors.textPrimary),
                    ),
                  ),
                  PopupMenuItem(
                    value: _FileSort.size,
                    child: Text(
                      'Size',
                      style: TextStyle(color: AppColors.textPrimary),
                    ),
                  ),
                ],
              ),

              // Direction toggle
              IconButton(
                tooltip: _sortAscending ? 'Ascending' : 'Descending',
                icon: Icon(
                  _sortAscending
                      ? Icons.arrow_upward_rounded
                      : Icons.arrow_downward_rounded,
                  color: AppColors.textSecondary,
                ),
                onPressed: () {
                  setState(() => _sortAscending = !_sortAscending);
                  _afterControlsChanged();
                },
              ),

              // Grid / list toggle
              IconButton(
                tooltip: _gridView ? 'List view' : 'Grid view',
                icon: Icon(
                  _gridView ? Icons.view_list_rounded : Icons.grid_view_rounded,
                  color: AppColors.textSecondary,
                ),
                onPressed: () => setState(() => _gridView = !_gridView),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// One grid cell. Mirrors FileListItem's visual language.
  Widget _buildGridCell(AppFile item) {
    return InkWell(
      onTap: () => _openItem(item),
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: Container(
        padding: const EdgeInsets.all(AppSpacing.sm),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(AppRadius.md),
          border: Border.all(color: AppColors.divider),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Center(
                child: Icon(
                  getFileIcon(item),
                  color: AppColors.accent,
                  size: 34,
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              item.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: AppColors.textPrimary,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              item.isFolder ? 'Folder' : item.formattedSize,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: AppColors.textTertiary,
                fontSize: 10,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Footer shown under the list: "showing X of Y" + Load more.
  Widget _buildLoadMoreFooter() {
    final shown = _loaded.length;

    if (shown == 0) return const SizedBox.shrink();

    // "Showing X of Y" is only true when the server told us Y. Since
    // F3 the laptop does; an older laptop does not, so then say what
    // is actually known instead.
    final label = _serverPaginated
        ? 'Showing $shown of $_total'
        : (shown == 1 ? '1 item' : '$shown items');

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        AppSpacing.lg,
        AppSpacing.xl,
        AppSpacing.xl,
      ),
      child: Column(
        children: [
          Text(
            label,
            style: const TextStyle(
              color: AppColors.textTertiary,
              fontSize: 12,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          if (_serverPaginated && _nextOffset < _total)
            OutlinedButton(
              onPressed: _loadingMore ? null : _loadMore,
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.accent,
                side: const BorderSide(color: AppColors.accent),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppRadius.md),
                ),
              ),
              child: _loadingMore
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: AppColors.accent,
                      ),
                    )
                  : const Text('Load more'),
            ),
        ],
      ),
    );
  }

  /// Rendered when the listing could not be loaded.
  ///
  /// Shows the real reason and an action that matches it, rather than
  /// the old "This folder is empty".
  Widget _buildFailureState(ApiFailure failure) {
    final IconData icon;

    switch (failure.kind) {
      case FailureKind.forbidden:
        icon = Icons.folder_off_rounded;
        break;
      case FailureKind.planLimit:
        icon = Icons.workspace_premium_outlined;
        break;
      case FailureKind.unauthorized:
        icon = Icons.lock_outline_rounded;
        break;
      default:
        icon = Icons.cloud_off_rounded;
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        AppSpacing.xxl,
        AppSpacing.xl,
        100,
      ),
      child: Center(
        child: Column(
          children: [
            Icon(icon, color: AppColors.textTertiary, size: 40),
            const SizedBox(height: AppSpacing.md),
            Text(
              failure.message,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 13,
              ),
            ),
            // F4: a plan limit offers the upgrade prompt.
            if (_isPlanRefusal(failure)) ...[
              const SizedBox(height: AppSpacing.lg),
              ElevatedButton(
                onPressed: () => UpgradeDialog.showIfPlanLimit(
                  context,
                  statusCode: failure.isPlanLimit ? 402 : failure.statusCode,
                  message: failure.message,
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.accent,
                  foregroundColor: Colors.black,
                ),
                child: const Text('See plans'),
              ),
            ],
            if (failure.isTransient) ...[
              const SizedBox(height: AppSpacing.lg),
              OutlinedButton(
                onPressed: _loadFirstPage,
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.accent,
                  side: const BorderSide(color: AppColors.accent),
                ),
                child: const Text('Try again'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// True when the listing was refused because of the plan (F4).
  /// The laptop sends some plan limits as 403 with a message.
  bool _isPlanRefusal(ApiFailure failure) {
    if (failure.isPlanLimit) return true;

    final status = failure.statusCode;

    return status != null &&
        ApiService.isPlanLimitResponse(status, failure.message);
  }

  /// Shared open behaviour: folder navigates, file opens details.
  void _openItem(AppFile item) {
    if (item.isFolder) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) {
            return FileBrowserScreen(
              directoryPath: item.path,
              displayName: item.name,
            );
          },
        ),
      );
    } else {
      showFileDetailsSheet(
        context,
        item,
        onChanged: _loadFiles,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      floatingActionButton: ValueListenableBuilder<List<TransferTask>>(
        valueListenable: TransferManager.instance.tasks,
        builder: (context, transfers, _) {
          final activeCount = transfers
              .where(
                  (t) => t.direction == TransferDirection.upload && t.isActive)
              .length;

          return FloatingActionButton(
            backgroundColor: AppColors.accent,
            foregroundColor: Colors.black,
            onPressed: () => _showUploadSheet(context),
            child: activeCount > 0
                ? SizedBox(
                    width: 28,
                    height: 28,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        const CircularProgressIndicator(
                          color: Colors.white,
                          strokeWidth: 2.5,
                        ),
                        Text(
                          '$activeCount',
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  )
                : const Icon(Icons.add_rounded),
          );
        },
      ),
      body: !_initialLoaded
          ? const Center(
              child: CircularProgressIndicator(
                color: AppColors.accent,
              ),
            )
          : Builder(
              builder: (context) {
                final items = _loaded;

                // Search + sort applied client-side to the server list.
                final controlled = _applyControls(items);

                return RefreshIndicator(
                  onRefresh: () async {
                    _searchController.clear();
                    _searchQuery = '';
                    await _loadFirstPage();
                  },
                  color: AppColors.accent,
                  child: CustomScrollView(
                    slivers: [
                      // Header
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(
                            AppSpacing.xl,
                            AppSpacing.md,
                            AppSpacing.xl,
                            0,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  if (!widget.embedded)
                                    IconButton(
                                      onPressed: () {
                                        Navigator.of(context).pop();
                                      },
                                      icon: const Icon(
                                        Icons.arrow_back_rounded,
                                      ),
                                    ),
                                  Expanded(
                                    child: Text(
                                      widget.embedded
                                          ? 'Files'
                                          : widget.displayName,
                                      style: Theme.of(context)
                                          .textTheme
                                          .headlineMedium,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(
                                height: AppSpacing.lg,
                              ),
                            ],
                          ),
                        ),
                      ),

                      // Search / sort / view controls
                      SliverToBoxAdapter(
                        child: _buildControlsBar(),
                      ),

                      // Empty state (after search filtering)
                      // Failure state. Must be checked BEFORE the empty
                      // state: a refused or unreachable directory is not
                      // an empty one, and saying so was the single most
                      // misleading message in the app (D02).
                      if (_loadFailure != null)
                        SliverToBoxAdapter(
                          child: _buildFailureState(_loadFailure!),
                        ),

                      // Empty state (after search filtering)
                      if (_loadFailure == null && controlled.isEmpty)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(
                              AppSpacing.xl,
                              AppSpacing.xxl,
                              AppSpacing.xl,
                              100,
                            ),
                            child: Center(
                              child: Column(
                                children: [
                                  Icon(
                                    _searchQuery.isEmpty
                                        ? Icons.folder_open_rounded
                                        : Icons.search_off_rounded,
                                    color: AppColors.textTertiary,
                                    size: 40,
                                  ),
                                  const SizedBox(height: AppSpacing.md),
                                  Text(
                                    _searchQuery.isEmpty
                                        ? 'This folder is empty'
                                        : 'No files match "$_searchQuery"',
                                    style: const TextStyle(
                                      color: AppColors.textSecondary,
                                      fontSize: 13,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      // Grid view
                      if (_gridView && controlled.isNotEmpty)
                        SliverPadding(
                          padding: const EdgeInsets.fromLTRB(
                            AppSpacing.xl,
                            AppSpacing.sm,
                            AppSpacing.xl,
                            100,
                          ),
                          sliver: SliverGrid(
                            gridDelegate:
                                const SliverGridDelegateWithFixedCrossAxisCount(
                              crossAxisCount: 2,
                              crossAxisSpacing: AppSpacing.md,
                              mainAxisSpacing: AppSpacing.md,
                              childAspectRatio: 1.15,
                            ),
                            delegate: SliverChildBuilderDelegate(
                              (context, i) {
                                return _buildGridCell(controlled[i]);
                              },
                              childCount: controlled.length,
                            ),
                          ),
                        ),

                      // List view
                      if (!_gridView && controlled.isNotEmpty)
                        SliverPadding(
                          padding: const EdgeInsets.fromLTRB(
                            AppSpacing.xl,
                            AppSpacing.sm,
                            AppSpacing.xl,
                            100,
                          ),
                          sliver: SliverList.separated(
                            itemCount: controlled.length,
                            separatorBuilder: (_, __) {
                              return const Divider(
                                height: 1,
                                color: AppColors.divider,
                              );
                            },
                            itemBuilder: (context, i) {
                              final item = controlled[i];

                              return FileListItem(
                                file: item,
                                onTap: () => _openItem(item),
                              );
                            },
                          ),
                        ),

                      // Showing X of Y + Load more
                      SliverToBoxAdapter(
                        child: _buildLoadMoreFooter(),
                      ),
                    ],
                  ),
                );
              },
            ),
    );
  }
}
