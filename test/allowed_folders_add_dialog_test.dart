// allowed_folders_add_dialog_test.dart
//
// Regression tests for the red screen that appeared immediately after
// tapping Add in the Add Allowed Folder dialog:
//
//   'package:flutter/src/widgets/framework.dart':
//   Failed assertion: line 6281 pos 12: '_dependents.isEmpty': is not true.
//
// Confirmed root cause: the dialog disposed its TextEditingControllers
// from a PopScope callback the instant the route was popped, while the
// route was still mounted and still rebuilding for its exit animation.
// A TextField then rebuilt against a disposed controller
// ("A TextEditingController was used after being disposed", thrown from
// _AnimatedState.didUpdateWidget), which interrupted the route's teardown
// and left the framework asserting in InheritedElement.debugDeactivated
// plus an AnimatedDefaultTextStyle dirty outside its build scope.
//
// These tests therefore pump through the closing animation and the frames
// after it, and assert that no exception escapes at any point.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/allowed_folders_screen.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'support/fake_secure_storage.dart';

/// A scripted stand-in for the Windows laptop server.
class _Laptop {
  _Laptop({this.allowStatus = 200});

  /// Status the laptop answers `POST /api/v1/folders/allow` with.
  final int allowStatus;

  final List<http.Request> requests = <http.Request>[];
  final List<Map<String, dynamic>> folders = <Map<String, dynamic>>[];

  http.Client get client => MockClient((http.Request request) async {
        requests.add(request);

        final path = request.url.path;

        if (path.endsWith('/api/v1/system/status')) {
          return http.Response(
            jsonEncode(<String, dynamic>{'home_directory': r'C:\Users\FAV-11'}),
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
        }

        if (path.endsWith('/api/v1/folders/allowed')) {
          return http.Response(
            jsonEncode(folders),
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
        }

        if (path.endsWith('/api/v1/folders/allow')) {
          if (allowStatus == 200) {
            final body = jsonDecode(request.body) as Map<String, dynamic>;

            folders.add(<String, dynamic>{
              'id': folders.length + 1,
              'alias': body['folder_alias'],
              'path': body['absolute_path'],
            });
          }

          return http.Response('', allowStatus);
        }

        return http.Response('unexpected ${request.method} $path', 404);
      });

  int get allowCalls => requests
      .where((http.Request r) => r.url.path.endsWith('/api/v1/folders/allow'))
      .length;

  int get folderLoads => requests
      .where(
          (http.Request r) => r.url.path.endsWith('/api/v1/folders/allowed'))
      .length;
}

Future<void> _pumpScreen(WidgetTester tester, _Laptop laptop) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});

  ApiService.setBaseUrlsForTesting(laptop: 'http://127.0.0.1:8000');
  ApiService.setHttpClientForTesting(laptop.client);

  await tester.pumpWidget(
    const MaterialApp(home: AllowedFoldersScreen()),
  );

  // Let the initial folder request resolve and the no-flash spinner
  // finish its quiet phase.
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _openDialog(WidgetTester tester) async {
  await tester.tap(find.byType(FloatingActionButton));
  await tester.pumpAndSettle();
}

Future<void> _fillAndTapAdd(
  WidgetTester tester, {
  String alias = 'Pictures',
  String path = r'C:\Users\FAV-11\Pictures',
}) async {
  final fields = find.byType(TextField);

  expect(fields, findsNWidgets(2));

  await tester.enterText(fields.at(0), alias);
  await tester.enterText(fields.at(1), path);
  await tester.pump();

  await tester.tap(find.widgetWithText(ElevatedButton, 'Add'));
}

/// Lets a snackbar time out so its still-pending timer does not fail the
/// test after the widget tree is disposed.
Future<void> _drainSnackBar(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 6));
  await tester.pumpAndSettle();
}

void main() {
  setUpSecureStorageMock();

  testWidgets('dialog opens over the list with the laptop home prefilled',
      (WidgetTester tester) async {
    final laptop = _Laptop();

    await _pumpScreen(tester, laptop);
    await _openDialog(tester);

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Add Allowed Folder'), findsOneWidget);
    expect(find.byType(TextField), findsNWidgets(2));

    // The path field starts at the home directory reported by the laptop.
    expect(find.text(r'C:\Users\FAV-11\'), findsOneWidget);

    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Add closes the dialog, refreshes the list, and reports no error',
      (WidgetTester tester) async {
    final laptop = _Laptop();

    await _pumpScreen(tester, laptop);
    expect(laptop.folderLoads, 1);

    await _openDialog(tester);
    await _fillAndTapAdd(tester);

    // Pumps through the pop, the closing animation, the allow request,
    // the parent refresh and the snackbar entrance.
    await tester.pumpAndSettle();

    expect(
      tester.takeException(),
      isNull,
      reason: 'No exception may escape while the dialog closes',
    );

    expect(find.byType(AlertDialog), findsNothing);
    expect(laptop.allowCalls, 1);

    // The folder was added and the parent screen reloaded its list.
    expect(laptop.folderLoads, 2);
    expect(find.text('Pictures'), findsOneWidget);
    expect(find.text('Folder added successfully'), findsOneWidget);

    await _drainSnackBar(tester);

    expect(tester.takeException(), isNull);
  });

  testWidgets('a repeated tap on Add does not submit the folder twice',
      (WidgetTester tester) async {
    final laptop = _Laptop();

    await _pumpScreen(tester, laptop);
    await _openDialog(tester);

    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'Pictures');
    await tester.enterText(fields.at(1), r'C:\Users\FAV-11\Pictures');
    await tester.pump();

    final addButton = find.widgetWithText(ElevatedButton, 'Add');

    // Two taps in the same frame: the first pops the route, the second
    // must be ignored by the dialog's submit guard.
    await tester.tap(addButton);
    await tester.tap(addButton, warnIfMissed: false);

    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(AlertDialog), findsNothing);
    expect(laptop.allowCalls, 1);

    await _drainSnackBar(tester);
  });

  testWidgets('a rejected folder shows the error and leaves the list alone',
      (WidgetTester tester) async {
    final laptop = _Laptop(allowStatus: 500);

    await _pumpScreen(tester, laptop);
    expect(laptop.folderLoads, 1);

    await _openDialog(tester);
    await _fillAndTapAdd(tester);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(AlertDialog), findsNothing);
    expect(laptop.allowCalls, 1);

    // No refresh on failure, and no phantom entry in the list.
    expect(laptop.folderLoads, 1);
    expect(find.text('Pictures'), findsNothing);
    expect(
      find.text('Could not add folder. Check the path.'),
      findsOneWidget,
    );

    await _drainSnackBar(tester);

    expect(tester.takeException(), isNull);
  });

  testWidgets('Cancel closes the dialog without adding anything',
      (WidgetTester tester) async {
    final laptop = _Laptop();

    await _pumpScreen(tester, laptop);
    await _openDialog(tester);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(AlertDialog), findsNothing);
    expect(laptop.allowCalls, 0);
    expect(find.text('Folder added successfully'), findsNothing);
  });

  testWidgets('a barrier tap dismisses the dialog cleanly',
      (WidgetTester tester) async {
    final laptop = _Laptop();

    await _pumpScreen(tester, laptop);
    await _openDialog(tester);

    // Outside the dialog, on the modal barrier.
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(AlertDialog), findsNothing);
    expect(laptop.allowCalls, 0);
  });

  testWidgets('no framework assertion across the closing animation frames',
      (WidgetTester tester) async {
    final laptop = _Laptop();

    await _pumpScreen(tester, laptop);
    await _openDialog(tester);
    await _fillAndTapAdd(tester);

    // The old bug only surfaced after the pop: the controllers were
    // disposed while the route was still rebuilding. Check every frame
    // of the transition, then the settled tree.
    for (var frame = 0; frame < 12; frame++) {
      await tester.pump(const Duration(milliseconds: 40));

      expect(
        tester.takeException(),
        isNull,
        reason: 'exception during closing frame $frame',
      );
    }

    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Pictures'), findsOneWidget);

    await _drainSnackBar(tester);

    expect(tester.takeException(), isNull);
  });
}
