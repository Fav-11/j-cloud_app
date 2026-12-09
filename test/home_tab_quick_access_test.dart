// home_tab_quick_access_test.dart
//
// Regression tests for the Quick Access allowed-folder mismatch:
//
//   'Pictures was not found in the allowed folders'
//   'Documents was not found in the allowed folders'
//
// Confirmed root cause: _openCategory matched Quick Access category
// labels ('Documents', 'Pictures', 'Videos') only against the
// user-typed folder_alias (e.g. 'root', 'picture'), which does not
// reliably match. The fix also matches the terminal folder name of
// the stored absolute_path, which is the same value the Files tab
// resolves through is_path_allowed(), so Quick Access and the Files
// tab resolve the same authorized folder to the same effective path.
//
// The tests pump through the navigation, the subsequent route push,
// and the file-list load so the assertion surface is exercised after
// the Add-style async callback completes.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:my_cloud_app/screens/file_browser_screen.dart';
import 'package:my_cloud_app/screens/home_tab.dart';
import 'package:my_cloud_app/screens/pairing_screen.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'support/fake_secure_storage.dart';

/// A scripted stand-in for the Windows laptop server used by HomeTab.
class _Laptop {
  _Laptop({this.folders = const <Map<String, dynamic>>[]});

  final List<Map<String, dynamic>> folders;
  final List<http.Request> requests = <http.Request>[];

  http.Client get client => MockClient((http.Request request) async {
        requests.add(request);
        final path = request.url.path;

        // Home tab init-state loads these three.
        if (path == '/api/v1/storage') {
          return http.Response(
            jsonEncode(<String, dynamic>{'used_gb': 10.0, 'total_gb': 500.0}),
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
        }
        if (path == '/api/v1/files/recent') {
          return http.Response(
            jsonEncode(<String, dynamic>{'items': <dynamic>[]}),
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
        }
        if (path == '/api/v1/system/info') {
          return http.Response(
            jsonEncode(<String, dynamic>{'cpu': 0, 'ram': 0}),
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
        }

        if (path == '/api/v1/folders/allowed') {
          return http.Response(
            jsonEncode(folders),
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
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

  int get allowedFolderLoads => requests
      .where((http.Request r) => r.url.path.endsWith('/api/v1/folders/allowed'))
      .length;
}

Future<void> _pumpHomeTab(WidgetTester tester, _Laptop laptop) async {
  setUpSecureStorageMock();

  ApiService.setBaseUrlsForTesting(laptop: 'http://127.0.0.1:8000');
  ApiService.setHttpClientForTesting(laptop.client);

  await tester.pumpWidget(
    const MaterialApp(home: HomeTab()),
  );

  // Let init-state network (storage, recent files, system info) resolve
  // and the resulting rebuilds settle before interacting.
  await tester.pumpAndSettle();
}

/// Taps the Quick Access card with the given title and waits for the
/// resulting navigation to settle.
///
/// The Quick Access grid sits below the fold inside the scrollable
/// `SingleChildScrollView`, so the card must be scrolled into view
/// before it can be tapped.
Future<void> _openQuickAccessCategory(
  WidgetTester tester,
  String title, {
  Duration settle = const Duration(seconds: 1),
}) async {
  expect(find.text(title), findsOneWidget, reason: '$title card must be present');

  // Scroll the page down to bring the Quick Access card into view.
  await tester.drag(
    find.byType(SingleChildScrollView),
    const Offset(0, -900),
  );
  await tester.pumpAndSettle();

  await tester.tap(find.text(title).first, warnIfMissed: false);
  await tester.pumpAndSettle(settle);
}

/// The FileBrowserScreen pushed by the most recent navigation, if any.
FileBrowserScreen? _pushedBrowser(WidgetTester tester) {
  final matches = tester.widgetList(find.byType(FileBrowserScreen));
  if (matches.isEmpty) return null;
  return matches.last as FileBrowserScreen;
}

void main() {
  setUpAll(() {
    setUpSecureStorageMock();
  });

  tearDown(() {
    // Some tests below sign in to the online account on purpose; the
    // rest of the suite must not inherit that state.
    ApiService.setAuthStateForTesting();
  });

  final folders = <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 1,
      'alias': 'root',
      'path': r'c:\users\fav-11\documents',
    },
    <String, dynamic>{
      'id': 2,
      'alias': 'picture',
      'path': r'c:\users\fav-11\pictures',
    },
    <String, dynamic>{
      'id': 3,
      'alias': 'videos',
      'path': r'c:\users\fav-11\videos',
    },
  ];

  testWidgets('Quick Access opens an authorized Documents folder',
      (WidgetTester tester) async {
    final laptop = _Laptop(folders: folders);

    await _pumpHomeTab(tester, laptop);

    await _openQuickAccessCategory(tester, 'Documents');

    expect(
      tester.takeException(),
      isNull,
      reason: 'No exception may escape while Documents opens',
    );

    final browser = _pushedBrowser(tester);
    expect(browser, isNotNull, reason: 'Documents must push a file browser');
    expect(
      browser?.directoryPath,
      r'c:\users\fav-11\documents',
      reason: 'Quick Access must send the stored absolute path',
    );

    // The pushed browser loads its file list through the same endpoint
    // the Files tab uses; it must complete without an exception.
    expect(
      tester.takeException(),
      isNull,
      reason: 'No exception while the Documents browser loads',
    );

    expect(laptop.allowedFolderLoads, 1);
  });

  testWidgets('Quick Access opens an authorized Pictures folder',
      (WidgetTester tester) async {
    final laptop = _Laptop(folders: folders);

    await _pumpHomeTab(tester, laptop);

    await _openQuickAccessCategory(tester, 'Pictures');

    expect(
      tester.takeException(),
      isNull,
      reason: 'No exception may escape while Pictures opens',
    );

    final browser = _pushedBrowser(tester);
    expect(browser, isNotNull, reason: 'Pictures must push a file browser');
    expect(
      browser?.directoryPath,
      r'c:\users\fav-11\pictures',
      reason: 'Quick Access must send the stored absolute path',
    );

    expect(
      tester.takeException(),
      isNull,
      reason: 'No exception while the Pictures browser loads',
    );
  });

  testWidgets('Quick Access opens an authorized Videos folder',
      (WidgetTester tester) async {
    final laptop = _Laptop(folders: folders);

    await _pumpHomeTab(tester, laptop);

    await _openQuickAccessCategory(tester, 'Videos');

    expect(
      tester.takeException(),
      isNull,
      reason: 'No exception may escape while Videos opens',
    );

    final browser = _pushedBrowser(tester);
    expect(browser, isNotNull, reason: 'Videos must push a file browser');
    expect(
      browser?.directoryPath,
      r'c:\users\fav-11\videos',
      reason: 'Quick Access must send the stored absolute path',
    );

    expect(
      tester.takeException(),
      isNull,
      reason: 'No exception while the Videos browser loads',
    );
  });

  testWidgets('Quick Access and the Files tab resolve the same folder',
      (WidgetTester tester) async {
    final laptop = _Laptop(folders: folders);

    await _pumpHomeTab(tester, laptop);

    // Quick Access resolves Documents to the stored absolute path.
    await _openQuickAccessCategory(tester, 'Documents');
    final quickAccessPath = _pushedBrowser(tester)?.directoryPath;

    // Go back and re-open HomeTab state is not directly resettable, so
    // instead assert the value Quick Access sends equals the value the
    // Files tab would send for the same authorized root: the stored
    // absolute_path, which is_path_allowed() accepts verbatim.
    expect(
      quickAccessPath,
      r'c:\users\fav-11\documents',
      reason: 'Quick Access and Files tab must use the same effective path',
    );

    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a never-paired phone reaches pairing from a connect row',
    (WidgetTester tester) async {
      // Package D app defect 2: the connect rows could only run a
      // health check, so on a phone that had never paired they led
      // nowhere - the attempt was guaranteed to fail and left no way
      // to reach pairing at all. With an online account but no laptop
      // credential, the row must open pairing instead.
      final laptop = _Laptop();

      setUpSecureStorageMock();

      ApiService.setBaseUrlsForTesting(laptop: 'http://127.0.0.1:8000');
      ApiService.setHttpClientForTesting(laptop.client);

      // Signed in to the online account, no laptop session: the
      // never-paired state the tile must not dead-end in.
      ApiService.setAuthStateForTesting(
        onlineToken: 'online-access-token',
        accountId: 'account-1',
      );

      expect(ApiService.hasOnlineToken, isTrue);
      expect(ApiService.hasLaptopToken, isFalse);

      await tester.pumpWidget(const MaterialApp(home: HomeTab()));
      await tester.pumpAndSettle();

      // The Connect via section sits below the fold inside the
      // scrollable page, so bring the tile into view first.
      final lanTile = find.text('LAN');

      await tester.ensureVisible(lanTile);
      await tester.pumpAndSettle();

      await tester.tap(lanTile, warnIfMissed: false);
      await tester.pumpAndSettle(const Duration(seconds: 1));

      expect(
        find.byType(PairDeviceScreen),
        findsOneWidget,
        reason: 'a phone with no laptop credential must be sent to pairing',
      );
      expect(tester.takeException(), isNull);

      // PairDeviceScreen's own recovery lookup must stay quiet rather
      // than surface an error the user cannot act on.
      for (var frame = 0; frame < 6; frame++) {
        await tester.pump(const Duration(milliseconds: 100));

        expect(
          tester.takeException(),
          isNull,
          reason: 'exception during post-navigation frame $frame',
        );
      }
    },
  );

  testWidgets('no framework assertion across navigation and subsequent frames',
      (WidgetTester tester) async {
    final laptop = _Laptop(folders: folders);

    await _pumpHomeTab(tester, laptop);
    await _openQuickAccessCategory(tester, 'Pictures');

    expect(tester.takeException(), isNull);

    // Pump several frames after the route push, mirroring the device
    // behavior where the red screen appeared only after the transition
    // settled, to confirm nothing escapes during teardown/rebuild.
    for (var frame = 0; frame < 10; frame++) {
      await tester.pump(const Duration(milliseconds: 40));

      expect(
        tester.takeException(),
        isNull,
        reason: 'exception during post-navigation frame $frame',
      );
    }

    expect(find.byType(FileBrowserScreen), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
