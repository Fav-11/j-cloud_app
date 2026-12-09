// lib/screens/send_to_another_app.dart
//
// F10 Phase 4: "Another app". Downloads the file to the phone for the
// hand-off, then gives it to Android with Share or Save as. All plans.
//
// Unlike Download File this does NOT require a chosen download folder:
// the app-storage copy is what Share / Save as read, and it is kept.
// When a folder has been chosen in Settings the finished download is
// also copied there. If no folder is chosen, or that copy fails, the
// transfer still completes and its note reads
// "Downloaded to app storage only" (TransferManager.appStorageOnlyNotice).
// Quota is consumed once, by the download itself; the folder copy is a
// local file operation and is never re-downloaded.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../models/app_file.dart';
import '../services/hand_over_service.dart';
import '../services/transfer_manager.dart';
import '../widgets/app_snack_bar.dart';

enum HandOverKind { share, saveAs }

Future<void> startSendToAnotherApp(
  ScaffoldMessengerState messenger,
  AppFile file,
  HandOverKind kind,
) async {
  final String savePath;
  try {
    final directory = await getApplicationDocumentsDirectory();
    savePath = '${directory.path}/${file.name}';
  } catch (e) {
    _show(messenger, 'Download error: $e', error: true);
    return;
  }

  final id = TransferManager.instance.enqueueDownload(
    filePath: file.path,
    fileName: file.name,
    savePath: savePath,
    // The hand-off needs the local copy: it is what Share and Save as
    // read from. The file is still copied into the download folder the
    // user chose, so it does not get lost there.
    keepTempCopy: true,
  );

  _show(
    messenger,
    kind == HandOverKind.share
        ? 'Downloading ${file.name}, then opening Share…'
        : 'Downloading ${file.name}, then opening Save as…',
  );

  final task = await _waitForFinish(id);
  // Cleared from Transfers, or cancelled by the user: do nothing.
  if (task == null || task.status == TransferStatus.cancelled) return;
  if (task.status != TransferStatus.completed) {
    _show(messenger, task.error ?? 'Download failed.', error: true);
    return;
  }

  // Android won't open the share sheet or the picker for an app in the
  // background, so wait until the user is back in the app.
  await _waitUntilVisible();

  final result = kind == HandOverKind.share
      ? await HandOverService.share(savePath)
      : await HandOverService.saveAs(savePath);

  if (result.error != null) {
    _show(messenger, result.error!, error: true);
  } else if (result.done && kind == HandOverKind.saveAs) {
    _show(messenger, 'Saved ${file.name}');
  }
}

/// Completes with the task once it is no longer queued or running, or
/// with null if it is removed from the list first.
Future<TransferTask?> _waitForFinish(String id) {
  final completer = Completer<TransferTask?>();
  final notifier = TransferManager.instance.tasks;
  var seen = false;

  void check() {
    if (completer.isCompleted) return;
    TransferTask? found;
    for (final t in notifier.value) {
      if (t.id == id) {
        found = t;
        break;
      }
    }
    if (found == null) {
      if (seen) {
        notifier.removeListener(check);
        completer.complete(null);
      }
      return;
    }
    seen = true;
    if (found.isActive) return;
    notifier.removeListener(check);
    completer.complete(found);
  }

  notifier.addListener(check);
  check();
  return completer.future;
}

Future<void> _waitUntilVisible() async {
  if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
    return;
  }
  final completer = Completer<void>();
  final listener = AppLifecycleListener(
    onResume: () {
      if (!completer.isCompleted) completer.complete();
    },
  );
  await completer.future;
  listener.dispose();
}

void _show(
  ScaffoldMessengerState messenger,
  String text, {
  bool error = false,
}) {
  if (!messenger.mounted) return;
  if (error) {
    AppSnackBar.error(messenger, text);
  } else {
    AppSnackBar.show(messenger, text);
  }
}
