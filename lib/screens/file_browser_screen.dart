// lib/screens/file_browser_screen.dart

import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import '../models/app_file.dart';
import '../models/api_result.dart';
import '../services/api_service.dart';
import '../services/download_location_service.dart';
import '../services/file_clipboard.dart';
import '../services/transfer_manager.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../utils/file_type_style.dart';
import '../widgets/app_snack_bar.dart';
import '../widgets/delayed_spinner.dart';
import '../widgets/entrance_item.dart';
import '../widgets/file_list_item.dart';
import '../widgets/pressable_scale.dart';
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

/// Choices previously squeezed beside the search field.
enum _BrowserOption { name, modified, size, direction, view }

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

  // F7: apply the search/sort work once per change, not once per build.
  // The held server list only changes through the page loaders, so a
  // monotonically bumped version compared against a remembered version
  // is enough to invalidate the cache.
  int _sourceVersion = 0;
  int _controlsCachedVersion = -1;
  String _controlsCacheKey = '';
  List<AppFile>? _controlsCache;

  // F7: the multi-page auto-load a search or sort triggers starts only
  // after a short pause in typing, not on the first keystroke.
  Timer? _searchDebounce;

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

  // ------------------------------------------------------------
  // SELECTION MODE (F2: Copy/Cut/Paste)
  // ------------------------------------------------------------
  bool _selectionMode = false;
  final Set<String> _selectedPaths = <String>{};
  final FileClipboard _clipboard = FileClipboard();

  @override
  void initState() {
    super.initState();
    _loadFirstPage();
    // Listen to clipboard changes to update paste button state
    _clipboard.addListener(_onClipboardChanged);
  }

  @override
  void dispose() {
    _clipboard.removeListener(_onClipboardChanged);
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _onClipboardChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _toggleSelectionMode(bool enabled) {
    setState(() {
      _selectionMode = enabled;
      if (!enabled) {
        _selectedPaths.clear();
      }
    });
  }

  void _toggleSelection(String path) {
    setState(() {
      if (_selectedPaths.contains(path)) {
        _selectedPaths.remove(path);
      } else {
        _selectedPaths.add(path);
      }
      // Exit selection mode if nothing selected
      if (_selectedPaths.isEmpty) {
        _selectionMode = false;
      }
    });
  }

  void _selectAll() {
    setState(() {
      _selectedPaths.clear();
      for (final file in _filteredFiles) {
        _selectedPaths.add(file.path);
      }
    });
  }

  void _clearSelection() {
    setState(() {
      _selectedPaths.clear();
      _selectionMode = false;
    });
  }

  Future<void> _copySelected() async {
    if (_selectedPaths.isEmpty) return;
    final files =
        _loaded.where((f) => _selectedPaths.contains(f.path)).toList();
    _clipboard.copy(files);
    _clearSelection();
    if (mounted) {
      AppSnackBar.show(
          ScaffoldMessenger.of(context), 'Copied ${files.length} item(s)');
    }
  }

  Future<void> _cutSelected() async {
    if (_selectedPaths.isEmpty) return;
    final files =
        _loaded.where((f) => _selectedPaths.contains(f.path)).toList();
    _clipboard.cut(files);
    _clearSelection();
    if (mounted) {
      AppSnackBar.show(
          ScaffoldMessenger.of(context), 'Cut ${files.length} item(s)');
    }
  }

  /// Downloads every selected file, one at a time.
  ///
  /// The batch shares the single-download destination rules: a usable
  /// download folder must be chosen first, and each file lands in app
  /// storage before being copied to that folder. Folders in the
  /// selection are skipped because they have no bytes to fetch. One
  /// failure never stops the rest; the final message reports what
  /// happened.
  Future<void> _downloadSelected() async {
    if (_selectedPaths.isEmpty) return;

    final messenger = ScaffoldMessenger.of(context);

    final locationState = await DownloadLocationService.state();

    if (locationState != DownloadLocationState.usable) {
      final message = DownloadLocationService.messageFor(locationState);
      if (!mounted) return;
      if (locationState == DownloadLocationState.none) {
        AppSnackBar.show(messenger, message);
      } else {
        AppSnackBar.error(messenger, message);
      }
      return;
    }

    final selected =
        _loaded.where((f) => _selectedPaths.contains(f.path)).toList();

    // Folders have no bytes to fetch; the batch is files only.
    final files = selected.where((f) => !f.isFolder).toList();
    final skippedFolders = selected.length - files.length;

    if (files.isEmpty) {
      AppSnackBar.show(messenger, 'Select at least one file to download.');
      return;
    }

    _clearSelection();

    late final List<BulkDownloadItem> items;

    try {
      items = await _buildBulkDownloadItems(files);
    } catch (e) {
      if (!mounted) return;
      AppSnackBar.error(messenger, 'Download error: $e');
      return;
    }

    await _runBulkDownload(
      messenger,
      items,
      skippedFolders: skippedFolders,
    );
  }

  /// Runs one bulk batch and reports it.
  ///
  /// Shared by the initial action and by "Retry failed", so a retry uses
  /// exactly the same sequential path, destination and summary text.
  Future<void> _runBulkDownload(
    ScaffoldMessengerState messenger,
    List<BulkDownloadItem> items, {
    int skippedFolders = 0,
  }) async {
    AppSnackBar.show(
      messenger,
      'Downloading ${items.length} file${items.length == 1 ? '' : 's'}…',
    );

    final summary =
        await TransferManager.instance.downloadBulkSequentially(items);

    if (!mounted) return;

    // The progress card is the live feedback; the summary replaces the
    // starting message instead of queueing behind it.
    messenger.hideCurrentSnackBar();

    final message = skippedFolders > 0
        ? '${summary.message} $skippedFolders folder(s) skipped.'
        : summary.message;

    if (summary.failedItems.isNotEmpty) {
      AppSnackBar.error(
        messenger,
        message,
        // Long enough to reach the action after reading the summary.
        duration: const Duration(seconds: 8),
        action: SnackBarAction(
          label: 'Retry failed',
          textColor: Colors.white,
          onPressed: () {
            if (!mounted) return;
            unawaited(_retryFailed(messenger, summary.failedItems));
          },
        ),
      );
    } else {
      AppSnackBar.show(messenger, message);
    }
  }

  /// Re-runs only the files that failed, through the same batch path.
  Future<void> _retryFailed(
    ScaffoldMessengerState messenger,
    List<BulkDownloadItem> items,
  ) async {
    messenger.hideCurrentSnackBar();
    await _runBulkDownload(messenger, items);
  }

  Future<List<BulkDownloadItem>> _buildBulkDownloadItems(
    List<AppFile> files,
  ) async {
    final directory = await getApplicationDocumentsDirectory();

    final paths = buildBulkDownloadPaths(
      directory.path,
      files.map((f) => f.name),
    );

    return [
      for (var i = 0; i < files.length; i++)
        BulkDownloadItem(
          filePath: files[i].path,
          fileName: files[i].name,
          savePath: paths[i],
        ),
    ];
  }

  Future<void> _paste() async {
    if (!_clipboard.hasItems) return;

    final destinationDirectory = widget.directoryPath ?? '';
    final isCut = _clipboard.operation == ClipboardOperation.cut;

    // Show progress dialog
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => const Center(
        child: CircularProgressIndicator(),
      ),
    );

    try {
      final results = await ApiService.copyOrMoveFiles(
        sourcePaths: _clipboard.items.map((f) => f.path).toList(),
        destinationDirectory: destinationDirectory,
        operation: isCut ? 'move' : 'copy',
      );

      if (!mounted) return;
      Navigator.of(context).pop(); // Close progress dialog

      if (results.isSuccess) {
        _clipboard.clear();
        _loadFiles(); // Refresh the file list
        if (mounted) {
          AppSnackBar.show(ScaffoldMessenger.of(context),
              isCut ? 'Moved successfully' : 'Copied successfully');
        }
      } else {
        if (mounted) {
          AppSnackBar.show(ScaffoldMessenger.of(context),
              'Paste failed: ${results.failure?.message ?? 'Unknown error'}');
        }
      }
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context).pop();
      AppSnackBar.show(ScaffoldMessenger.of(context), 'Paste failed: $e');
    }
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
        _sourceVersion++;
        _serverPaginated = false;
        return;
      }

      final page = result.data!;

      _loadFailure = null;
      _loaded = page.items;
      _total = page.total;
      _nextOffset = page.items.length;
      _sourceVersion++;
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
      _sourceVersion++;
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

  /// The filtered and sorted list of files.
  List<AppFile> get _filteredFiles {
    return _applyControls(_loaded);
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

    AppSnackBar.show(
      ScaffoldMessenger.of(context),
      'Uploading ${file.path.split(Platform.pathSeparator).last}…',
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
                    LucideIcons.image,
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
                    LucideIcons.file,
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
                    LucideIcons.folderPlus,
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
                    AppSnackBar.error(
                      ScaffoldMessenger.of(context),
                      result.message,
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

  Future<void> _showBrowserOptions() async {
    FocusScope.of(context).unfocus();
    final reduceMotion = MediaQuery.of(context).disableAnimations;
    final picked = await showGeneralDialog<_BrowserOption>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Close file options',
      barrierColor: Colors.black54,
      transitionDuration: Duration(milliseconds: reduceMotion ? 0 : 350),
      pageBuilder: (dialogContext, animation, secondaryAnimation) {
        Widget option(_BrowserOption value, IconData icon, String title,
            {bool selected = false}) {
          return ListTile(
            leading: Icon(icon, color: AppColors.accent),
            title: Text(
              title,
              style: TextStyle(
                color: selected ? AppColors.accent : AppColors.textPrimary,
              ),
            ),
            trailing: selected
                ? const Icon(LucideIcons.check,
                    color: AppColors.accent, size: 18)
                : null,
            onTap: () => Navigator.of(dialogContext).pop(value),
          );
        }

        return SafeArea(
          child: Align(
            alignment: Alignment.topRight,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 80, 24, 24),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 360,
                  maxHeight: MediaQuery.of(dialogContext).size.height * 0.65,
                ),
                child: Material(
                  color: AppColors.surface,
                  elevation: 12,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(AppRadius.lg),
                    side: const BorderSide(color: AppColors.textTertiary),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        option(_BrowserOption.name, LucideIcons.fileText,
                            'Sort by name',
                            selected: _sort == _FileSort.name),
                        option(_BrowserOption.modified, LucideIcons.calendar,
                            'Sort by date modified',
                            selected: _sort == _FileSort.modified),
                        option(_BrowserOption.size, LucideIcons.hardDrive,
                            'Sort by size',
                            selected: _sort == _FileSort.size),
                        const Divider(height: 1, color: AppColors.divider),
                        option(
                          _BrowserOption.direction,
                          _sortAscending
                              ? LucideIcons.arrowDown
                              : LucideIcons.arrowUp,
                          _sortAscending
                              ? 'Switch to descending'
                              : 'Switch to ascending',
                        ),
                        option(
                          _BrowserOption.view,
                          _gridView ? LucideIcons.list : LucideIcons.layoutGrid,
                          _gridView
                              ? 'Switch to list view'
                              : 'Switch to grid view',
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
      transitionBuilder: (context, animation, secondaryAnimation, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, -0.12),
              end: Offset.zero,
            ).animate(curved),
            child: child,
          ),
        );
      },
    );
    if (!mounted || picked == null) return;
    setState(() {
      switch (picked) {
        case _BrowserOption.name:
        case _BrowserOption.modified:
        case _BrowserOption.size:
          final selected = picked == _BrowserOption.name
              ? _FileSort.name
              : picked == _BrowserOption.modified
                  ? _FileSort.modified
                  : _FileSort.size;
          if (_sort == selected) {
            _sortAscending = !_sortAscending;
          } else {
            _sort = selected;
            _sortAscending = true;
          }
          break;
        case _BrowserOption.direction:
          _sortAscending = !_sortAscending;
          break;
        case _BrowserOption.view:
          _gridView = !_gridView;
          break;
      }
    });
    _afterControlsChanged();
  }

  Widget _buildControlsBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        0,
        AppSpacing.xl,
        AppSpacing.md,
      ),
      child: TextField(
        controller: _searchController,
        onChanged: (v) {
          setState(() => _searchQuery = v);

          // F7: filtering the already-held list is cheap and stays
          // immediate so typing feels live, but the multi-page
          // auto-load it can trigger waits for a short pause instead
          // of firing on the first keystroke.
          _searchDebounce?.cancel();
          _searchDebounce = Timer(const Duration(milliseconds: 300), () {
            if (mounted) _afterControlsChanged();
          });
        },
        style: const TextStyle(color: AppColors.textPrimary, fontSize: 14),
        decoration: InputDecoration(
          hintText: 'Search files',
          filled: true,
          fillColor: AppColors.surface,
          prefixIcon: const Icon(
            LucideIcons.search,
            color: AppColors.accent,
            size: 20,
          ),
          suffixIcon: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_searchQuery.isNotEmpty)
                IconButton(
                  tooltip: 'Clear search',
                  icon: const Icon(LucideIcons.x,
                      color: AppColors.textTertiary, size: 18),
                  onPressed: () {
                    _searchController.clear();
                    setState(() => _searchQuery = '');
                  },
                ),
              IconButton(
                tooltip: 'File options',
                icon: const Icon(LucideIcons.ellipsisVertical,
                    color: AppColors.accent, size: 22),
                onPressed: _showBrowserOptions,
              ),
            ],
          ),
          contentPadding:
              const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(AppRadius.md),
            borderSide: const BorderSide(color: AppColors.divider),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(AppRadius.md),
            borderSide: const BorderSide(color: AppColors.divider),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(AppRadius.md),
            borderSide: const BorderSide(color: AppColors.accent),
          ),
        ),
      ),
    );
  }

  /// One grid cell. Mirrors FileListItem's visual language.
  Widget _buildGridCell(AppFile item) {
    final isSelected = _selectionMode && _selectedPaths.contains(item.path);

    return Stack(
      children: [
        InkWell(
          onTap: () {
            if (_selectionMode) {
              _toggleSelection(item.path);
            } else {
              _openItem(item);
            }
          },
          onLongPress: () {
            if (!_selectionMode) {
              _toggleSelectionMode(true);
              _toggleSelection(item.path);
            }
          },
          borderRadius: BorderRadius.circular(AppRadius.md),
          child: Container(
            padding: const EdgeInsets.all(AppSpacing.sm),
            decoration: BoxDecoration(
              color: isSelected
                  ? AppColors.accent.withValues(alpha: 0.15)
                  : AppColors.surface,
              borderRadius: BorderRadius.circular(AppRadius.md),
              border: Border.all(
                color: isSelected ? AppColors.accent : AppColors.divider,
                width: isSelected ? 2 : 1,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Center(
                    child: Icon(
                      getFileIcon(item),
                      color: isSelected
                          ? AppColors.accent
                          : fileTypeStyle(item.name, isFolder: item.isFolder)
                              .color,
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
        ),
        if (_selectionMode)
          Positioned(
            top: 4,
            right: 4,
            child: Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                color: isSelected ? AppColors.accent : AppColors.surface,
                borderRadius: BorderRadius.circular(11),
                border: Border.all(
                  color: isSelected ? AppColors.accent : AppColors.textTertiary,
                  width: 2,
                ),
              ),
              child: isSelected
                  ? const Icon(
                      LucideIcons.check,
                      color: Colors.black,
                      size: 14,
                    )
                  : null,
            ),
          ),
      ],
    );
  }

  /// A list item with selection support.
  Widget _buildSelectableListItem(AppFile item, bool isSelected) {
    return Stack(
      children: [
        InkWell(
          onTap: () {
            if (_selectionMode) {
              _toggleSelection(item.path);
            } else {
              _openItem(item);
            }
          },
          onLongPress: () {
            if (!_selectionMode) {
              _toggleSelectionMode(true);
              _toggleSelection(item.path);
            }
          },
          borderRadius: BorderRadius.circular(AppRadius.md),
          child: Container(
            color: isSelected
                ? AppColors.accent.withValues(alpha: 0.1)
                : Colors.transparent,
            child: FileListItem(
              file: item,
              // IMPORTANT: leave this null. A no-op callback here takes
              // part in the gesture arena and beats the outer InkWell,
              // which is what silently broke tapping rows (details sheet
              // and folder navigation) after long-press selection landed.
              onTap: null,
            ),
          ),
        ),
        if (_selectionMode)
          Positioned(
            left: 4,
            top: 0,
            bottom: 0,
            child: Center(
              child: Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  color: isSelected ? AppColors.accent : AppColors.surface,
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(
                    color:
                        isSelected ? AppColors.accent : AppColors.textTertiary,
                    width: 2,
                  ),
                ),
                child: isSelected
                    ? const Icon(
                        LucideIcons.check,
                        color: Colors.black,
                        size: 14,
                      )
                    : null,
              ),
            ),
          ),
      ],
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
        icon = LucideIcons.folderX;
        break;
      case FailureKind.planLimit:
        icon = LucideIcons.badgeCheck;
        break;
      case FailureKind.unauthorized:
        icon = LucideIcons.lock;
        break;
      default:
        icon = LucideIcons.cloudOff;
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

  /// Shared open behaviour: both files and folders open the details
  /// sheet. A folder's primary action is Open Folder, so navigation is
  /// explicit while the same Rename/Delete actions remain available.
  void _openItem(AppFile item) {
    if (item.isFolder) {
      showFileDetailsSheet(
        context,
        item,
        onChanged: _loadFiles,
        onOpenFolder: () {
          if (!mounted) return;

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
        },
      );
    } else {
      showFileDetailsSheet(
        context,
        item,
        onChanged: _loadFiles,
      );
    }
  }

  PreferredSizeWidget _buildDefaultAppBar() {
    final hasClipboardItems = _clipboard.hasItems;

    return AppBar(
      primary: !widget.embedded,
      automaticallyImplyLeading: false,
      backgroundColor: AppColors.background,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      leading: widget.embedded
          ? null
          : IconButton(
              tooltip: 'Back',
              icon: const Icon(LucideIcons.arrowLeft, color: AppColors.accent),
              onPressed: () => Navigator.of(context).pop(),
            ),
      title: Tooltip(
        message: widget.embedded ? 'Files' : widget.displayName,
        child: Text(
          widget.embedded ? 'Files' : widget.displayName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: AppColors.textPrimary,
            fontSize: 20,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      actions: hasClipboardItems
          ? [
              IconButton(
                tooltip: 'Paste',
                icon:
                    const Icon(LucideIcons.clipboard, color: AppColors.accent),
                onPressed: _paste,
              ),
            ]
          : null,
      bottom: PreferredSize(
        preferredSize: const Size.fromHeight(72),
        child: _buildControlsBar(),
      ),
    );
  }

  PreferredSizeWidget _buildSelectionAppBar() {
    return AppBar(
      primary: !widget.embedded,
      automaticallyImplyLeading: false,
      backgroundColor: AppColors.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      leading: IconButton(
        tooltip: 'Cancel selection',
        icon: const Icon(LucideIcons.x, color: AppColors.accent),
        onPressed: _clearSelection,
      ),
      title: Text(
        '${_selectedPaths.length} selected',
        style: const TextStyle(
          color: AppColors.textPrimary,
          fontSize: 20,
          fontWeight: FontWeight.w600,
        ),
      ),
      actions: [
        IconButton(
          tooltip: 'Select all',
          icon: const Icon(LucideIcons.checkSquare, color: AppColors.accent),
          onPressed: _selectAll,
        ),
        IconButton(
          tooltip: 'Download selected',
          icon: const Icon(LucideIcons.download, color: AppColors.accent),
          onPressed: _selectedPaths.isEmpty ? null : _downloadSelected,
        ),
        IconButton(
          tooltip: 'Copy',
          icon: const Icon(LucideIcons.copy, color: AppColors.accent),
          onPressed: _selectedPaths.isEmpty ? null : _copySelected,
        ),
        IconButton(
          tooltip: 'Cut',
          icon: const Icon(LucideIcons.scissors, color: AppColors.accent),
          onPressed: _selectedPaths.isEmpty ? null : _cutSelected,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      // The root shell already owns the safe-area inset for embedded tabs.
      // Standalone folder routes reserve the phone status bar themselves.
      appBar: _selectionMode ? _buildSelectionAppBar() : _buildDefaultAppBar(),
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
                          color: Colors.black,
                          strokeWidth: 2.5,
                        ),
                        Text(
                          '$activeCount',
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.black,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  )
                : const Icon(LucideIcons.plus),
          );
        },
      ),
      body: !_initialLoaded
          ? const Center(child: DelayedSpinner())
          : Builder(
              builder: (context) {
                final items = _loaded;

                // Search + sort applied client-side to the server list,
                // but only when something actually changed (F7): the
                // item version bumped by a page load, or a search/sort
                // edit. Without this, every frame re-filtered and
                // re-sorted up to _maxAutoLoad entries.
                final cacheKey =
                    '$_sort|$_sortAscending|${_searchQuery.trim().toLowerCase()}';

                if (_controlsCache == null ||
                    _controlsCachedVersion != _sourceVersion ||
                    _controlsCacheKey != cacheKey) {
                  _controlsCache = _applyControls(items);
                  _controlsCachedVersion = _sourceVersion;
                  _controlsCacheKey = cacheKey;
                }

                final controlled = _controlsCache!;

                return RefreshIndicator(
                  onRefresh: () async {
                    _searchController.clear();
                    _searchQuery = '';
                    await _loadFirstPage();
                  },
                  color: AppColors.accent,
                  child: CustomScrollView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    slivers: [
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
                            child: EntranceItem(
                              index: 0,
                              child: Center(
                                child: Column(
                                  children: [
                                    Icon(
                                      _searchQuery.isEmpty
                                          ? LucideIcons.folderOpen
                                          : LucideIcons.searchX,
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
                                return EntranceItem(
                                  index: i,
                                  child: PressableScale(
                                    child: _buildGridCell(controlled[i]),
                                  ),
                                );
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
                              final isSelected = _selectionMode &&
                                  _selectedPaths.contains(item.path);

                              return EntranceItem(
                                index: i,
                                child: PressableScale(
                                  child: _buildSelectableListItem(
                                      item, isSelected),
                                ),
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
