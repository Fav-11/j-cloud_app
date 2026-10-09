// F10 Phase 2: "Save to Google Drive" from the file details sheet.
//
// Put this file in the SAME folder as file_details_sheet.dart.
//
// Same order of checks as Save to OneDrive, so the user is never sent
// through the Google sign-in only to be refused afterwards:
//   1. this item is a non-empty file;
//   2. the plan is not clearly Basic/Locked (the laptop still makes the
//      final Premium decision);
//   3. the laptop is reachable through remote access and supports
//      cloud saves;
//   4. Google sign-in (skipped when already signed in);
//   5. folder picker (starts in the "J-Cloud" folder);
//   6. the save is handed to the Transfers list.

import 'package:flutter/material.dart';

import '../models/app_file.dart';
import '../services/api_service.dart';
import '../services/cloud/cloud_source.dart';
import '../services/cloud/google_drive_service.dart';
import '../services/transfer_manager.dart';
import '../theme/app_colors.dart';
import 'cloud_folder_picker.dart';

Future<void> startSaveToGoogleDrive(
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
    say('Only files can be saved to Google Drive for now.');
    return;
  }
  if (file.size <= 0) {
    say('Empty files can\'t be saved to Google Drive yet.');
    return;
  }

  // Soft check only. Unknown plan names are let through; the laptop
  // answers 402 if the account is not Premium.
  final plan = ApiService.subscriptionPlan.trim().toLowerCase();
  if (plan == 'basic' || plan == 'locked') {
    say('Saving to Google Drive is part of the Premium plan.');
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
        'Your laptop app needs updating before it can save to Google Drive.',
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

  final drive = GoogleDriveService.instance;

  try {
    await drive.ensureSignedIn();
  } on CloudAccountException catch (e) {
    if (!e.cancelled) say(e.message, error: true);
    return;
  }

  final choice = await navigator.push<CloudFolderChoice>(
    MaterialPageRoute<CloudFolderChoice>(
      builder: (_) => CloudFolderPicker(fileName: file.name, source: drive),
    ),
  );
  if (choice == null) return;

  final label = 'Google Drive › ${choice.label}';

  TransferManager.instance.enqueueCloudSave(
    filePath: file.path,
    fileName: file.name,
    totalBytes: file.size,
    provider: 'google_drive',
    destinationLabel: label,
    createSession: () => drive.createUploadSession(
      folderId: choice.folderId,
      fileName: file.name,
      totalBytes: file.size,
    ),
  );

  say('Saving ${file.name} to $label. Follow it in Transfers.');
}
