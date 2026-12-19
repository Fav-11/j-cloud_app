// test/server_status_badge_test.dart
//
// Regression tests for ServerStatusBadge labels. Pins the user-facing text
// for each status so a future rename can't slip through unnoticed.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:my_cloud_app/widgets/server_status_badge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ServerStatusBadge labels', () {
    testWidgets('online renders ONLINE', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: ServerStatusBadge(status: ServerStatus.online)),
      );
      expect(find.text('ONLINE'), findsOneWidget);
    });

    testWidgets('unreachable renders OFFLINE', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ServerStatusBadge(status: ServerStatus.unreachable),
        ),
      );
      expect(find.text('OFFLINE'), findsOneWidget);
    });

    testWidgets('blocked renders BLOCKED', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: ServerStatusBadge(status: ServerStatus.blocked)),
      );
      expect(find.text('BLOCKED'), findsOneWidget);
    });

    testWidgets('cloudOffline renders BAD NETWORK CONNECTION', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: ServerStatusBadge(status: ServerStatus.cloudOffline),
      ));
      expect(find.text('BAD NETWORK CONNECTION'), findsOneWidget);
    });

    testWidgets('checking renders CHECKING', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: ServerStatusBadge(status: ServerStatus.checking)),
      );
      expect(find.text('CHECKING'), findsOneWidget);
    });
  });
}
