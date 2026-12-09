// download_location_service_test.dart
//
// Stage 1 / Feature 6: distinguishes "never selected" from "selected but
// permission revoked" before an explicit download is queued.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/download_location_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.jcloud.mycloud/download_location');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('no saved folder is none and uses the exact required message', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    expect(await DownloadLocationService.state(), DownloadLocationState.none);
    expect(
      DownloadLocationService.messageFor(DownloadLocationState.none),
      'Select a download location',
    );
  });

  test('saved folder with a revoked permission is invalid', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'download_location_tree_uri': 'content://tree/downloads',
      'download_location_tree_name': 'Download',
    });

    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'hasFolderPermission');
      expect(call.arguments['treeUri'], 'content://tree/downloads');
      return false;
    });

    expect(
      await DownloadLocationService.state(),
      DownloadLocationState.invalid,
    );
    expect(
      DownloadLocationService.messageFor(DownloadLocationState.invalid),
      contains('no longer available'),
    );
  });

  test('saved folder with a live write permission is usable', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'download_location_tree_uri': 'content://tree/downloads',
      'download_location_tree_name': 'Download',
    });

    messenger.setMockMethodCallHandler(channel, (call) async => true);

    expect(
      await DownloadLocationService.state(),
      DownloadLocationState.usable,
    );
  });

  test('a missing platform probe is treated as invalid, not usable', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'download_location_tree_uri': 'content://tree/downloads',
      'download_location_tree_name': 'Download',
    });

    // No mock handler: the real channel is absent in this test process.
    expect(
      await DownloadLocationService.state(),
      DownloadLocationState.invalid,
    );
  });
}
