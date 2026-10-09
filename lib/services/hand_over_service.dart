// lib/services/hand_over_service.dart
//
// F10 Phase 4. Hands a file that is already on the phone to Android:
// - share():  Android's share sheet (send to any app).
// - saveAs(): Android's file picker (choose a folder, or a cloud app such
//             as Dropbox or Drive that appears in the picker).
//
// The Android side lives in MainActivity.kt and SharedFileProvider.kt.
// No package is added to pubspec.yaml.

import 'package:flutter/services.dart';

class HandOverResult {
  const HandOverResult._(this.done, this.error);

  const HandOverResult.done() : this._(true, null);
  const HandOverResult.cancelled() : this._(false, null);
  const HandOverResult.failed(String message) : this._(false, message);

  /// True when Android accepted the file (share sheet opened, or the
  /// file was written to the chosen place).
  final bool done;

  /// A user-facing reason, or null.
  final String? error;

  /// The user backed out without choosing anything.
  bool get cancelled => !done && error == null;
}

class HandOverService {
  HandOverService._();

  static const MethodChannel _channel =
      MethodChannel('com.jcloud.mycloud/hand_over');

  /// Opens the share sheet for the file at [path].
  static Future<HandOverResult> share(String path) async {
    try {
      await _channel.invokeMethod<bool>('share', <String, Object>{
        'path': path,
      });
      return const HandOverResult.done();
    } on PlatformException catch (e) {
      return HandOverResult.failed(
        e.message ?? 'The share sheet could not be opened.',
      );
    } on MissingPluginException {
      return const HandOverResult.failed(
        'Share needs a full rebuild of the app.',
      );
    }
  }

  /// Opens Save as for the file at [path] and copies it to the place the
  /// user picks.
  static Future<HandOverResult> saveAs(String path) async {
    try {
      final outcome = await _channel.invokeMethod<String>(
        'saveAs',
        <String, Object>{'path': path},
      );
      if (outcome == 'saved') return const HandOverResult.done();
      return const HandOverResult.cancelled();
    } on PlatformException catch (e) {
      return HandOverResult.failed(
        e.message ?? 'The file could not be saved.',
      );
    } on MissingPluginException {
      return const HandOverResult.failed(
        'Save as needs a full rebuild of the app.',
      );
    }
  }
}
