// home_folder_actions_test.dart
//
// Task B: a folder row in Home's recents opens the SAME shared details /
// action sheet the Files tab uses, with Open Folder / Rename / Delete
// Folder. Open Folder pushes the file browser for that folder. File rows
// keep their existing details sheet.
//
// The laptop is a scripted HTTP client, so HomeTab runs its real load
// paths. No production seam was added for these tests.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/file_browser_screen.dart';
import 'package:my_cloud_app/screens/home_tab.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'support/fake_secure_storage.dart';

const String _laptop = 'http://127.0.0.1:8000';
const String _folderPath = r'C:\Users\Test\Projects';
const String _filePath = r'C:\Users\Test\Projects\report.pdf';

const List<Map<String, dynamic>> _recents = <Map<String, dynamic>>[
  <String, dynamic>{
    'name': 'Projects',
    'path': _folderPath,
    'is_directory': true,
    'size_bytes': 0,
    'modified_time': '2026-11-18T09:00:00Z',
  },
  <String, dynamic>{
    'name': 'report.pdf',
    'path': _filePath,
    'is_directory': false,
    'size_bytes': 4096,
    'modified_time': '2026-11-17T09:00:00Z',
  },
];

http.Client _laptopClient() {
  return MockClient((http.Request request) async {
    final path = request.url.path;

    if (path == '/api/v1/health') {
      return http.Response(
        jsonEncode(<String, dynamic>{'service': 'j-cloud-laptop'}),
        200,
        headers: <String, String>{'content-type': 'application/json'},
      );
    }
    if (path == '/api/v1/storage') {
      return http.Response(
        jsonEncode(<String, dynamic>{'used_gb': 1.0, 'total_gb': 500.0}),
        200,
        headers: <String, String>{'content-type': 'application/json'},
      );
    }
    if (path == '/api/v1/files/recent') {
      return http.Response(
        jsonEncode(<String, dynamic>{'items': _recents}),
        200,
        headers: <String, String>{'content-type': 'application/json'},
      );
    }
    if (path == '/api/v1/system/info') {
      // The system-info cards read nested maps for cpu / ram / windows.
      return http.Response(
        jsonEncode(<String, dynamic>{
          'cpu': <String, dynamic>{},
          'ram': <String, dynamic>{},
          'windows': <String, dynamic>{},
        }),
        200,
        headers: <String, String>{'content-type': 'application/json'},
      );
    }
    if (path == '/api/v1/folders/allowed') {
      return http.Response('[]', 200,
          headers: <String, String>{'content-type': 'application/json'});
    }
    if (path == '/api/v1/files/browse') {
      return http.Response(
        jsonEncode(<String, dynamic>{'items': <dynamic>[], 'total': 0}),
        200,
        headers: <String, String>{'content-type': 'application/json'},
      );
    }

    return http.Response('unexpected ${request.method} $path', 404);
  });
}

Future<void> _pumpHomeTab(WidgetTester tester) async {
  setUpSecureStorageMock();
  SharedPreferences.setMockInitialValues(<String, Object>{});

  final client = _laptopClient();

  ApiService.setLocalAddressForTesting(_laptop);
  ApiService.setBaseUrlsForTesting(laptop: _laptop);
  ApiService.setHttpClientForTesting(client);

  // Resolve through the production path so Home is in its connected
  // state and loads its real recents, rather than the offline shortcut.
  await ApiService.resolveActiveUrl();
  expect(ApiService.isOffline, isFalse);

  await tester.pumpWidget(const MaterialApp(home: HomeTab()));
  await tester.pumpAndSettle();
}

/// Brings a recents row into the viewport and taps it.
Future<void> _tapRecent(WidgetTester tester, String name) async {
  final row = find.text(name);
  expect(row, findsOneWidget, reason: '$name must be in the recents list');

  await tester.ensureVisible(row);
  await tester.pumpAndSettle();

  await tester.tap(row);
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(() {
    setUpSecureStorageMock();
  });

  tearDown(() {
    ApiService.setLocalAddressForTesting(null);
  });

  testWidgets('tapping a Home folder opens the shared folder action sheet',
      (WidgetTester tester) async {
    await _pumpHomeTab(tester);

    await _tapRecent(tester, 'Projects');

    // The one shared details sheet, with folder actions only.
    expect(find.text('Open Folder'), findsOneWidget);
    expect(find.text('Rename'), findsOneWidget);
    expect(find.text('Delete Folder'), findsOneWidget);

    expect(find.text('Preview'), findsNothing);
    expect(find.text('Download File'), findsNothing);
    expect(find.text('Share'), findsNothing);
    expect(find.text('Save as…'), findsNothing);
    expect(find.text('Delete File'), findsNothing);

    expect(tester.takeException(), isNull);
  });

  testWidgets('Open Folder navigates into the tapped Home folder',
      (WidgetTester tester) async {
    await _pumpHomeTab(tester);
    await _tapRecent(tester, 'Projects');

    await tester.tap(find.text('Open Folder'));
    await tester.pumpAndSettle();

    final browsers = tester.widgetList<FileBrowserScreen>(find.byType(
      FileBrowserScreen,
    ));

    expect(browsers, isNotEmpty);
    expect(browsers.last.directoryPath, _folderPath);
    expect(browsers.last.displayName, 'Projects');
    expect(tester.takeException(), isNull);
  });

  testWidgets('folder Rename and Delete remain wired to their dialogs',
      (WidgetTester tester) async {
    await _pumpHomeTab(tester);

    // Rename: the shared sheet's Rename opens the rename dialog.
    await _tapRecent(tester, 'Projects');
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Projects'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Delete: Delete Folder opens the folder-specific confirmation.
    await _tapRecent(tester, 'Projects');
    await tester.tap(find.text('Delete Folder'));
    await tester.pumpAndSettle();

    expect(find.text('Delete this item?'), findsOneWidget);
    expect(
      find.textContaining('and everything inside it will be permanently'),
      findsOneWidget,
    );

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
  });

  testWidgets('a Home file tap keeps the existing file details sheet',
      (WidgetTester tester) async {
    await _pumpHomeTab(tester);

    await _tapRecent(tester, 'report.pdf');

    expect(find.text('Preview'), findsOneWidget);
    expect(find.text('Download File'), findsOneWidget);
    expect(find.text('Rename'), findsOneWidget);
    expect(find.text('Delete File'), findsOneWidget);

    expect(find.text('Open Folder'), findsNothing);
    expect(find.text('Delete Folder'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
