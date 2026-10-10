import 'package:flutter/material.dart';
import '../models/app_file.dart';
import '../services/api_service.dart';
import '../services/transfer_manager.dart';
import '../theme/app_colors.dart';
import 'package:path_provider/path_provider.dart';
import '../theme/app_tokens.dart';
import 'file_viewer_screen.dart';
import 'save_to_onedrive.dart';
import 'save_to_google_drive.dart';
import 'send_to_another_app.dart';
import '../widgets/upgrade_dialog.dart';

void showFileDetailsSheet(
  BuildContext context,
  AppFile file, {
  VoidCallback? onChanged,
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
              Row(
                children: [
                  Icon(file.icon, color: AppColors.accent, size: 32),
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
                          '${file.typeLabel} • ${file.sizeLabel}',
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
              const SizedBox(height: AppSpacing.xl),
              const Divider(color: AppColors.divider),
              ListTile(
                leading: const Icon(
                  Icons.visibility_outlined,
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
              ListTile(
                leading: const Icon(
                  Icons.download_rounded,
                  color: AppColors.textPrimary,
                ),
                title: const Text(
                  'Download File',
                  style: TextStyle(color: AppColors.textPrimary),
                ),
                onTap: () async {
                  Navigator.pop(context);

                  try {
                    final directory = await getApplicationDocumentsDirectory();

                    final savePath = '${directory.path}/${file.name}';

                    // Queue the download instead of blocking here.
                    // It now appears in the Transfers screen with
                    // live progress and a cancel action.
                    TransferManager.instance.enqueueDownload(
                      filePath: file.path,
                      fileName: file.name,
                      savePath: savePath,
                    );

                    messenger.showSnackBar(
                      SnackBar(
                        content: Text(
                          'Downloading ${file.name}…',
                        ),
                      ),
                    );
                  } catch (e) {
                    messenger.showSnackBar(
                      SnackBar(
                        content: Text('Download error: $e'),
                        backgroundColor: AppColors.danger,
                      ),
                    );
                  }
                },
              ),
              // F10: send the file from the laptop straight to OneDrive.
              // The phone-storage download above is unchanged.
              if (!file.isFolder)
                ListTile(
                  leading: const Icon(
                    Icons.cloud_upload_outlined,
                    color: AppColors.textPrimary,
                  ),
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
              // F10 Phase 2: same, to the user's Google Drive (J-Cloud folder).
              if (!file.isFolder)
                ListTile(
                  leading: const Icon(
                    Icons.add_to_drive_outlined,
                    color: AppColors.textPrimary,
                  ),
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
              // F10 Phase 4: download to the phone, then hand the file to
              // another app. All plans. The downloaded copy is kept.
              if (!file.isFolder)
                ListTile(
                  leading: const Icon(
                    Icons.share_outlined,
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
                    startSendToAnotherApp(messenger, file, HandOverKind.share);
                  },
                ),
              if (!file.isFolder)
                ListTile(
                  leading: const Icon(
                    Icons.save_alt_rounded,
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
                    startSendToAnotherApp(messenger, file, HandOverKind.saveAs);
                  },
                ),
              ListTile(
                leading: const Icon(Icons.drive_file_rename_outline_rounded,
                    color: AppColors.textPrimary),
                title: const Text('Rename',
                    style: TextStyle(color: AppColors.textPrimary)),
                onTap: () {
                  Navigator.pop(context);
                  _showRenameDialog(context, file, onChanged);
                },
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline_rounded,
                    color: AppColors.danger),
                title: const Text('Delete File',
                    style: TextStyle(color: AppColors.danger)),
                onTap: () {
                  Navigator.pop(context);
                  _confirmDelete(context, file, onChanged);
                },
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
                messenger.showSnackBar(
                  SnackBar(
                      content: Text(result.message),
                      backgroundColor: AppColors.danger),
                );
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
        '"${file.name}" will be permanently deleted from your laptop. This cannot be undone.',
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
                messenger.showSnackBar(
                  SnackBar(
                      content: Text(result.message),
                      backgroundColor: AppColors.danger),
                );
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