// stage1_ui_test.dart
//
// Stage 1 UI probes:
//   * RootShell shows the persistent laptop-offline indicator.
//   * Logged-out users can see the public Windows installer link.
//   * Folder details expose Open Folder/Rename/Delete, not file-only
//     Preview/Download actions.
//   * File details retain their existing file actions.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/models/app_file.dart';
import 'package:my_cloud_app/screens/file_details_sheet.dart';
import 'package:my_cloud_app/screens/login_screen.dart';
import 'package:my_cloud_app/screens/root_shell.dart';
import 'package:my_cloud_app/services/transfer_manager.dart';

AppFile _folder() => AppFile(
      name: 'Documents',
      path: r'C:\Users\Test\Documents',
      isFolder: true,
      size: 0,
      modified: DateTime(2026, 11, 18),
    );

AppFile _file() => AppFile(
      name: 'report.pdf',
      path: r'C:\Users\Test\Documents\report.pdf',
      isFolder: false,
      size: 4096,
      modified: DateTime(2026, 11, 18),
    );

Future<void> _pumpDetails(
  WidgetTester tester,
  AppFile item, {
  VoidCallback? onOpenFolder,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () => showFileDetailsSheet(
              context,
              item,
              onOpenFolder: onOpenFolder,
            ),
            child: const Text('Show details'),
          ),
        ),
      ),
    ),
  );

  await tester.tap(find.text('Show details'));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const downloadChannel = MethodChannel('com.jcloud.mycloud/download_location');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(downloadChannel, null);
  });

  testWidgets('RootShell shows the persistent laptop-offline indicator',
      (WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: RootShell()));
    await tester.pump();

    expect(
      find.textContaining('Laptop offline'),
      findsOneWidget,
    );
  });

  testWidgets('signed-out LoginScreen offers the public installer link',
      (WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: LoginScreen()));
    await tester.pump();

    expect(find.text('Download Windows Server'), findsOneWidget);
    expect(find.text('SIGN IN'), findsOneWidget);
  });

  testWidgets('folder details use Open Folder and hide file-only actions',
      (WidgetTester tester) async {
    var opened = false;

    await _pumpDetails(
      tester,
      _folder(),
      onOpenFolder: () => opened = true,
    );

    expect(find.text('Open Folder'), findsOneWidget);
    expect(find.text('Rename'), findsOneWidget);
    expect(find.text('Delete Folder'), findsOneWidget);
    expect(find.text('Preview'), findsNothing);
    expect(find.text('Download File'), findsNothing);
    expect(find.text('Share'), findsNothing);
    expect(find.text('Save as…'), findsNothing);

    await tester.tap(find.text('Open Folder'));
    await tester.pumpAndSettle();

    expect(opened, isTrue);
  });

  testWidgets('file details retain Preview and Download actions',
      (WidgetTester tester) async {
    await _pumpDetails(tester, _file());

    expect(find.text('Preview'), findsOneWidget);
    expect(find.text('Download File'), findsOneWidget);
    expect(find.text('Rename'), findsOneWidget);
    expect(find.text('Delete File'), findsOneWidget);
    expect(find.text('Open Folder'), findsNothing);
  });

  testWidgets(
      'download with no location shows the exact snackbar and queues nothing',
      (WidgetTester tester) async {
    await _pumpDetails(tester, _file());

    final before = TransferManager.instance.tasks.value.length;

    await tester.tap(find.text('Download File'));
    await tester.pumpAndSettle();

    expect(find.text('Select a download location'), findsOneWidget);
    expect(TransferManager.instance.tasks.value.length, before,
        reason: 'no download may be queued without a destination');
  });

  testWidgets('revoked download permission is distinguished from no selection',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'download_location_tree_uri': 'content://tree/downloads',
      'download_location_tree_name': 'Download',
    });
    messenger.setMockMethodCallHandler(downloadChannel, (call) async => false);

    await _pumpDetails(tester, _file());

    final before = TransferManager.instance.tasks.value.length;

    await tester.tap(find.text('Download File'));
    await tester.pumpAndSettle();

    expect(find.textContaining('no longer available'), findsOneWidget);
    expect(find.text('Select a download location'), findsNothing);
    expect(TransferManager.instance.tasks.value.length, before);
  });
}
