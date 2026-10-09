// F10 Phase 1b: "Save to OneDrive" from the file details sheet.
//
// Put this file in the SAME folder as file_details_sheet.dart.
//
// Order of checks is chosen so the user is never sent through the
// Microsoft sign-in only to be refused afterwards:
//   1. this item is a non-empty file;
//   2. the plan is not clearly Basic/Locked (the laptop still makes the
//      final Premium decision);
//   3. the laptop is reachable through remote access and supports
//      cloud saves;
//   4. Microsoft sign-in (skipped when already signed in);
//   5. folder picker;
//   6. the save is handed to the Transfers list.

import 'package:flutter/material.dart';

import '../models/app_file.dart';
import '../services/api_service.dart';
import '../services/cloud/onedrive_service.dart';
import '../services/transfer_manager.dart';
import '../theme/app_colors.dart';
import 'cloud_folder_picker.dart';

Future<void> startSaveToOneDrive(
  NavigatorState navigator,
  ScaffoldMessengerState messenger,
  AppFile file,
) async {
  void say(String text, {bool error = false}) {
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(text),
        backgroundColor: error ? AppColors.danger : null,
      ),
    );
  }

  if (file.isFolder) {
    say('Only files can be saved to OneDrive for now.');
    return;
  }
  if (file.size <= 0) {
    say('Empty files can\'t be saved to OneDrive yet.');
    return;
  }

  // Soft check only. Unknown plan names are let through; the laptop
  // answers 402 if the account is not Premium.
  final plan = ApiService.subscriptionPlan.trim().toLowerCase();
  if (plan == 'basic' || plan == 'locked') {
    say('Saving to OneDrive is part of the Premium plan.');
    return;
  }

  say('Checking your laptop…');
  final support = await ApiService.checkExportSupport();
  switch (support) {
    case ExportSupport.supported:
      break;
    case ExportSupport.noRemoteAccess:
      say(
        'Cloud saves go through remote access, which isn\'t available. '
        'Turn on remote access in the laptop app, then try again.',
        error: true,
      );
      return;
    case ExportSupport.laptopNeedsUpdate:
      say(
        'Your laptop app needs updating before it can save to OneDrive.',
        error: true,
      );
      return;
    case ExportSupport.unreachable:
      say(
        'Could not reach your laptop through remote access. Check that it '
        'is on and online, then try again.',
        error: true,
      );
      return;
  }
  messenger.hideCurrentSnackBar();

  try {
    await OneDriveService.instance.ensureSignedIn();
  } on OneDriveException catch (e) {
    if (!e.cancelled) say(e.message, error: true);
    return;
  }

  final choice = await navigator.push<CloudFolderChoice>(
    MaterialPageRoute<CloudFolderChoice>(
      builder: (_) => CloudFolderPicker(
        fileName: file.name,
        source: OneDriveService.instance,
      ),
    ),
  );
  if (choice == null) return;

  final label = 'OneDrive › ${choice.label}';

  TransferManager.instance.enqueueCloudSave(
    filePath: file.path,
    fileName: file.name,
    totalBytes: file.size,
    provider: 'onedrive',
    destinationLabel: label,
    createSession: () => OneDriveService.instance.createUploadSession(
      folderId: choice.folderId,
      fileName: file.name,
    ),
  );

  say('Saving ${file.name} to $label. Follow it in Transfers.');
}
