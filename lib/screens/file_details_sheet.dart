import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../widgets/brand_icon.dart';
import '../models/app_file.dart';
import '../services/api_service.dart';
import '../services/download_location_service.dart';
import '../services/transfer_manager.dart';
import '../theme/app_colors.dart';
import 'package:path_provider/path_provider.dart';
import '../theme/app_tokens.dart';
import '../widgets/app_snack_bar.dart';
import '../widgets/entrance_item.dart';
import '../widgets/pressable_scale.dart';
import 'file_viewer_screen.dart';
import 'save_to_onedrive.dart';
import 'save_to_google_drive.dart';
import 'send_to_another_app.dart';
import '../widgets/upgrade_dialog.dart';

void showFileDetailsSheet(
  BuildContext context,
  AppFile file, {
  VoidCallback? onChanged,
  VoidCallback? onOpenFolder,
}) {
  final messenger = ScaffoldMessenger.of(context);
  final navigator = Navigator.of(context);
  showModalBottomSheet(
    context: context,
    backgroundColor: AppColors.surface,
    // Lets the sheet grow past half the screen; the scroll view below
    // covers phones too short for every option.
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.xl)),
    ),
    builder: (context) {
      return SafeArea(
        child: SingleChildScrollView(
          child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // The sheet's own slide-up comes from Flutter; these
              // staggered entries (one shot, AppMotion-capped) give the
              // contents the small settle in. PressableScale is a raw
              // Listener, so the row ListTiles keep tap ownership.
              EntranceItem(
                index: 0,
                child: Row(
                  children: [
                    Icon(file.icon, color: file.iconColor, size: 32),
                    const SizedBox(width: AppSpacing.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            file.name,
                            style: const TextStyle(
                              color: AppColors.textPrimary,
                              fontWeight: FontWeight.bold,
                              fontSize: 16,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Text(
                            file.isFolder
                                ? 'Folder'
                                : '${file.typeLabel} • ${file.sizeLabel}',
                            style: const TextStyle(
                              color: AppColors.textTertiary,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: AppSpacing.xl),
              const Divider(color: AppColors.divider),
              // Folders get Open Folder as their primary action; files keep
              // Preview. Both still share Rename and Delete below.
              if (file.isFolder)
                EntranceItem(
                  index: 1,
                  child: PressableScale(
                    child: ListTile(
                      leading: const Icon(
                        LucideIcons.folderOpen,
                        color: AppColors.textPrimary,
                      ),
                      title: const Text(
                        'Open Folder',
                        style: TextStyle(color: AppColors.textPrimary),
                      ),
                      onTap: () {
                        Navigator.pop(context);
                        onOpenFolder?.call();
                      },
                    ),
                  ),
                )
              else
                EntranceItem(
                  index: 1,
                  child: PressableScale(
                    child: ListTile(
                      leading: const Icon(
                        LucideIcons.eye,
                        color: AppColors.textPrimary,
                      ),
                      title: const Text(
                        'Preview',
                        style: TextStyle(color: AppColors.textPrimary),
                      ),
                      onTap: () {
                        Navigator.pop(context);
                        navigator.push(
                          MaterialPageRoute(
                            builder: (_) => FileViewerScreen(file: file),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              // Downloads need a valid Android destination before they are
              // queued. Share and Save as stay independent of that.
              if (!file.isFolder)
                EntranceItem(
                  index: 2,
                  child: PressableScale(
                    child: ListTile(
                      leading: const Icon(
                        LucideIcons.download,
                        color: AppColors.textPrimary,
                      ),
                      title: const Text(
                        'Download File',
                        style: TextStyle(color: AppColors.textPrimary),
                      ),
                      onTap: () async {
                        final locationState =
                            await DownloadLocationService.state();

                        if (!context.mounted) return;

                        if (locationState != DownloadLocationState.usable) {
                          Navigator.pop(context);

                          final message = DownloadLocationService.messageFor(
                            locationState,
                          );

                          if (locationState == DownloadLocationState.none) {
                            AppSnackBar.show(messenger, message);
                          } else {
                            AppSnackBar.error(messenger, message);
                          }

                          return;
                        }

                        Navigator.pop(context);

                        try {
                          final directory =
                              await getApplicationDocumentsDirectory();

                          final savePath = '${directory.path}/${file.name}';

                          // Queue the download instead of blocking here.
                          // It now appears in the Transfers screen with
                          // live progress and a cancel action.
                          TransferManager.instance.enqueueDownload(
                            filePath: file.path,
                            fileName: file.name,
                            savePath: savePath,
                          );

                          AppSnackBar.show(
                            messenger,
                            'Downloading ${file.name}…',
                          );
                        } catch (e) {
                          AppSnackBar.error(messenger, 'Download error: $e');
                        }
                      },
                    ),
                  ),
                ),
              // F10: send the file from the laptop straight to OneDrive.
              // The phone-storage download above is unchanged.
              if (!file.isFolder)
                EntranceItem(
                  index: 3,
                  child: PressableScale(
                    child: ListTile(
                      leading: const BrandIcon(brand: AppBrand.oneDrive),
                      title: const Text(
                        'Save to OneDrive',
                        style: TextStyle(color: AppColors.textPrimary),
                      ),
                      subtitle: const Text(
                        'Premium · sent straight from your laptop',
                        style: TextStyle(
                          color: AppColors.textTertiary,
                          fontSize: 12,
                        ),
                      ),
                      onTap: () {
                        Navigator.pop(context);
                        startSaveToOneDrive(navigator, messenger, file);
                      },
                    ),
                  ),
                ),
              // F10 Phase 2: same, to the user's Google Drive (J-Cloud folder).
              if (!file.isFolder)
                EntranceItem(
                  index: 4,
                  child: PressableScale(
                    child: ListTile(
                      leading: const BrandIcon(brand: AppBrand.googleDrive),
                      title: const Text(
                        'Save to Google Drive',
                        style: TextStyle(color: AppColors.textPrimary),
                      ),
                      subtitle: const Text(
                        'Premium · sent straight from your laptop',
                        style: TextStyle(
                          color: AppColors.textTertiary,
                          fontSize: 12,
                        ),
                      ),
                      onTap: () {
                        Navigator.pop(context);
                        startSaveToGoogleDrive(navigator, messenger, file);
                      },
                    ),
                  ),
                ),
              // F10 Phase 4: download to the phone, then hand the file to
              // another app. All plans. The downloaded copy is kept.
              if (!file.isFolder)
                EntranceItem(
                  index: 5,
                  child: PressableScale(
                    child: ListTile(
                      leading: const Icon(
                        LucideIcons.share2,
                        color: AppColors.textPrimary,
                      ),
                      title: const Text(
                        'Share',
                        style: TextStyle(color: AppColors.textPrimary),
                      ),
                      subtitle: const Text(
                        'Downloads to your phone, then sends it to an app',
                        style: TextStyle(
                          color: AppColors.textTertiary,
                          fontSize: 12,
                        ),
                      ),
                      onTap: () {
                        Navigator.pop(context);
                        startSendToAnotherApp(
                            messenger, file, HandOverKind.share);
                      },
                    ),
                  ),
                ),
              if (!file.isFolder)
                EntranceItem(
                  index: 6,
                  child: PressableScale(
                    child: ListTile(
                      leading: const Icon(
                        LucideIcons.download,
                        color: AppColors.textPrimary,
                      ),
                      title: const Text(
                        'Save as…',
                        style: TextStyle(color: AppColors.textPrimary),
                      ),
                      subtitle: const Text(
                        'Downloads to your phone, then pick a folder or app',
                        style: TextStyle(
                          color: AppColors.textTertiary,
                          fontSize: 12,
                        ),
                      ),
                      onTap: () {
                        Navigator.pop(context);
                        startSendToAnotherApp(
                            messenger, file, HandOverKind.saveAs);
                      },
                    ),
                  ),
                ),
              EntranceItem(
                index: 7,
                child: PressableScale(
                  child: ListTile(
                    leading: const Icon(LucideIcons.pencil,
                        color: AppColors.textPrimary),
                    title: const Text('Rename',
                        style: TextStyle(color: AppColors.textPrimary)),
                    onTap: () {
                      Navigator.pop(context);
                      _showRenameDialog(context, file, onChanged);
                    },
                  ),
                ),
              ),
              EntranceItem(
                index: 8,
                child: PressableScale(
                  child: ListTile(
                    leading: const Icon(LucideIcons.trash2,
                        color: AppColors.danger),
                    title: Text(
                      file.isFolder ? 'Delete Folder' : 'Delete File',
                      style: const TextStyle(color: AppColors.danger),
                    ),
                    onTap: () {
                      Navigator.pop(context);
                      _confirmDelete(context, file, onChanged);
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
        ),
      );
    },
  );
}

void _showRenameDialog(
    BuildContext parentContext, AppFile file, VoidCallback? onChanged) {
  final controller = TextEditingController(text: file.name);
  final messenger = ScaffoldMessenger.of(parentContext);

  showDialog(
    context: parentContext,
    builder: (dialogContext) => AlertDialog(
      backgroundColor: AppColors.surface,
      title:
          const Text('Rename', style: TextStyle(color: AppColors.textPrimary)),
      content: TextField(
        controller: controller,
        autofocus: true,
        style: const TextStyle(color: AppColors.textPrimary),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel')),
        TextButton(
          onPressed: () async {
            String newName = controller.text.trim();

            if (!file.isFolder) {
              final oldExtension = file.name.contains('.')
                  ? file.name.substring(file.name.lastIndexOf('.'))
                  : '';

              if (oldExtension.isNotEmpty &&
                  !newName.toLowerCase().endsWith(oldExtension.toLowerCase())) {
                newName += oldExtension;
              }
            }
            if (newName.isEmpty || newName == file.name) {
              Navigator.pop(dialogContext);
              return;
            }
            Navigator.pop(dialogContext);
            // Typed variant: surfaces the real reason on failure
            // (e.g. "An item with that name already exists.") instead
            // of a generic message.
            final result = await ApiService.renameFileTyped(
              file.path,
              newName,
            );
            if (result.success) {
              onChanged?.call();
            } else {
              // F4: a plan limit opens the upgrade prompt.
              final handled = parentContext.mounted &&
                  await UpgradeDialog.showIfPlanLimit(
                    parentContext,
                    statusCode: result.statusCode,
                    message: result.message,
                  );

              if (!handled) {
                AppSnackBar.error(messenger, result.message);
              }
            }
          },
          child: const Text('Rename'),
        ),
      ],
    ),
  );
}

void _confirmDelete(
    BuildContext parentContext, AppFile file, VoidCallback? onChanged) {
  final messenger = ScaffoldMessenger.of(parentContext);

  showDialog(
    context: parentContext,
    builder: (dialogContext) => AlertDialog(
      backgroundColor: AppColors.surface,
      title: const Text('Delete this item?',
          style: TextStyle(color: AppColors.textPrimary)),
      content: Text(
        file.isFolder
            ? '"${file.name}" and everything inside it will be permanently '
                'deleted from your laptop. This cannot be undone.'
            : '"${file.name}" will be permanently deleted from your laptop. '
                'This cannot be undone.',
        style: const TextStyle(color: AppColors.textSecondary),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel')),
        TextButton(
          onPressed: () async {
            Navigator.pop(dialogContext);
            // Typed variant: surfaces the real reason on failure
            // (e.g. a permission or not-found message) instead of a
            // generic message.
            final result = await ApiService.deleteFileTyped(
              path: file.path,
            );
            if (result.success) {
              onChanged?.call();
            } else {
              // F4: a plan limit opens the upgrade prompt.
              final handled = parentContext.mounted &&
                  await UpgradeDialog.showIfPlanLimit(
                    parentContext,
                    statusCode: result.statusCode,
                    message: result.message,
                  );

              if (!handled) {
                AppSnackBar.error(messenger, result.message);
              }
            }
          },
          child:
              const Text('Delete', style: TextStyle(color: AppColors.danger)),
        ),
      ],
    ),
  );
}