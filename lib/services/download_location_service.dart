// lib/services/download_location_service.dart
//
// Where finished downloads end up.
//
// The user picks a folder once in Settings (see the download-location
// entry there) and the app remembers it. Every finished download is
// then copied into that folder through Android's Storage Access
// Framework, and the temporary copy used for Share / Save as is kept
// so those hand-offs still work.
//
// The Android side lives in MainActivity.kt. No package is added to
// pubspec.yaml.

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The folder downloads are copied into.
class DownloadLocation {
  const DownloadLocation({required this.treeUri, required this.name});

  /// The tree address Android gave us.
  final String treeUri;

  /// The folder's own name, e.g. "Download".
  final String name;
}

/// Whether an explicit download currently has somewhere usable to go.
enum DownloadLocationState {
  /// The user has never selected a folder.
  none,

  /// A folder was selected, but its saved permission is no longer valid.
  invalid,

  /// A folder is selected and its write permission is still held.
  usable,
}

/// Why a folder choice did not happen.
enum DownloadLocationResult {
  /// The user picked a folder.
  chosen,

  /// The user backed out without choosing anything.
  cancelled,

  /// The phone refused: no folder picker, or the permission was lost.
  failed,
}

class DownloadLocationService {
  DownloadLocationService._();

  static const MethodChannel _channel =
      MethodChannel('com.jcloud.mycloud/download_location');

  static const String _uriKey = 'download_location_tree_uri';
  static const String _nameKey = 'download_location_tree_name';

  // SharedPreferences already caches its instance; keeping a second
  // cache here made tests (and a mocked preference reset) see stale
  // values.
  static Future<SharedPreferences> _prefsAsync() {
    return SharedPreferences.getInstance();
  }

  /// The saved folder, or null when the user has not picked one yet.
  static Future<DownloadLocation?> current() async {
    final prefs = await _prefsAsync();
    final uri = prefs.getString(_uriKey);
    if (uri == null || uri.isEmpty) return null;
    final name = prefs.getString(_nameKey) ?? 'Selected folder';
    return DownloadLocation(treeUri: uri, name: name);
  }

  /// Checks both the saved choice and the Android permission behind it.
  ///
  /// A saved URI alone is not enough: the user can revoke the folder
  /// access in Android settings, or the provider can drop the persisted
  /// grant. That is distinct from never having chosen a folder.
  static Future<DownloadLocationState> state() async {
    final location = await current();
    if (location == null) return DownloadLocationState.none;

    try {
      final granted = await _channel.invokeMethod<bool>(
        'hasFolderPermission',
        {'treeUri': location.treeUri},
      );
      return granted == true
          ? DownloadLocationState.usable
          : DownloadLocationState.invalid;
    } on PlatformException {
      return DownloadLocationState.invalid;
    } on MissingPluginException {
      return DownloadLocationState.invalid;
    }
  }

  /// User-facing text for a missing or unusable download location.
  static String messageFor(DownloadLocationState state) {
    switch (state) {
      case DownloadLocationState.none:
        return 'Select a download location';
      case DownloadLocationState.invalid:
        return 'Your selected download folder is no longer available. '
            'Choose it again in Settings.';
      case DownloadLocationState.usable:
        return '';
    }
  }

  /// Asks the user for a folder and remembers it.
  ///
  /// On success the new folder replaces the old one and the permission
  /// for the old one is given up.
  static Future<DownloadLocationResult> chooseFolder() async {
    final Map<dynamic, dynamic>? picked;
    try {
      picked = await _channel.invokeMethod<Map<dynamic, dynamic>>('pickFolder');
    } on PlatformException {
      return DownloadLocationResult.failed;
    } on MissingPluginException {
      return DownloadLocationResult.failed;
    }

    if (picked == null) return DownloadLocationResult.cancelled;

    final uri = picked['uri'] as String?;
    final name = picked['name'] as String? ?? 'Selected folder';
    if (uri == null || uri.isEmpty) return DownloadLocationResult.failed;

    final prefs = await _prefsAsync();
    final previous = prefs.getString(_uriKey);
    if (previous != null && previous != uri) {
      // Give up the permission for the folder the user walked away from.
      await _release(previous);
    }
    await prefs.setString(_uriKey, uri);
    await prefs.setString(_nameKey, name);
    return DownloadLocationResult.chosen;
  }

  /// Forgets the saved folder and gives up its permission.
  static Future<void> clear() async {
    final prefs = await _prefsAsync();
    final previous = prefs.getString(_uriKey);
    if (previous != null) await _release(previous);
    await prefs.remove(_uriKey);
    await prefs.remove(_nameKey);
  }

  /// Copies the finished download at [path] into the saved folder.
  ///
  /// Returns the name the file ended up with, or null when there is no
  /// saved folder or the copy failed. The caller keeps the temporary
  /// file either way: Share and Save as read from it.
  static Future<String?> saveDownload({
    required String path,
    required String fileName,
  }) async {
    final location = await current();
    if (location == null) return null;
    try {
      final name = await _channel.invokeMethod<String>('copyToFolder', {
        'treeUri': location.treeUri,
        'path': path,
        'fileName': fileName,
      });
      return name;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static Future<void> _release(String treeUri) async {
    try {
      await _channel.invokeMethod<bool>('releaseFolder', {
        'treeUri': treeUri,
      });
    } on PlatformException {
      // Losing the permission is not worth telling the user about.
    } on MissingPluginException {
      // Same: the app just keeps the old folder.
    }
  }
}
