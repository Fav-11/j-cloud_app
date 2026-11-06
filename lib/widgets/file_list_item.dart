//lib/widgets/file_list_item.dart
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../models/app_file.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../utils/file_type_style.dart';

String formatRelativeTime(DateTime? dateTime) {
  if (dateTime == null) return 'Unknown date';
  final diff = DateTime.now().difference(dateTime);
  if (diff.inDays > 365) return '${(diff.inDays / 365).floor()}y ago';
  if (diff.inDays > 30) return '${(diff.inDays / 30).floor()}m ago';
  if (diff.inDays > 0) return '${diff.inDays}d ago';
  if (diff.inHours > 0) return '${diff.inHours}h ago';
  if (diff.inMinutes > 0) return '${diff.inMinutes}m ago';
  return 'Just now';
}

/// The icon for [file]. Kept as a function because the browser screen and
/// the list item both call it; the colour comes from
/// [fileTypeStyle] so every surface draws the same file the same way.
IconData getFileIcon(AppFile file) =>
    fileTypeStyle(file.name, isFolder: file.isFolder).icon;

/// A single row in a file list.
///
/// D20: `onMoreTap` has been removed. It was a REQUIRED constructor
/// parameter that `build` never referenced, so every call site was
/// forced to supply a callback that could not fire. Both call sites
/// passed the same "open the details sheet" closure they already pass
/// via `onTap`, so nothing is lost.
///
/// `getFileType()` has also been removed -- `build` inlined the
/// identical extension logic rather than calling it.
class FileListItem extends StatelessWidget {
  final AppFile file;

  /// Tap handler for this row.
  ///
  /// Nullable on purpose: when the row is wrapped by its own InkWell
  /// (the file browser's selectable list), a non-null no-op here WOULD
  /// WIN the tap against the parent InkWell - Flutter's gesture arena
  /// gives the innermost detector that declares a gesture the win - so
  /// the parent's real handler never runs. Passing null leaves this
  /// InkWell out of the arena and lets the wrapper own the tap.
  final VoidCallback? onTap;

  const FileListItem({
    super.key,
    required this.file,
    this.onTap,
  });

  /// Extension label shown in the subtitle. Private and used, unlike the
  /// public `getFileType()` it replaces.
  String get _extensionLabel {
    if (!file.name.contains('.')) return 'FILE';
    final ext = file.name.split('.').last;
    return ext.isEmpty ? 'FILE' : ext.toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          vertical: 8,
          horizontal: 4,
        ),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(
                getFileIcon(file),
                color: fileTypeStyle(file.name, isFolder: file.isFolder).color,
                size: 20,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    file.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    file.isFolder
                        ? 'Folder \u00b7 ${formatRelativeTime(file.modified)}'
                        : '$_extensionLabel \u00b7 ${file.formattedSize}'
                            ' \u00b7 ${formatRelativeTime(file.modified)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: AppColors.textTertiary,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            const Icon(
              LucideIcons.chevronRight,
              color: AppColors.textTertiary,
              size: 20,
            ),
          ],
        ),
      ),
    );
  }
}
